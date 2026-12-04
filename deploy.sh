#!/usr/bin/env bash
#
# Driftsättning. Körs på produktionsservern, i projektets rotkatalog.
#
#   ./deploy.sh              Driftsätter senaste origin/main
#   ./deploy.sh rollback     Backar den senaste deployen (kod och dess migrationer)
#   ./deploy.sh rollback -y  Samma sak, utan bekräftelsefråga
#   ./deploy.sh --from X     Kör alla steg även om koden redan är hämtad, med X som återställningspunkt
#
# Valfritt: PHP_FPM_SERVICE=php8.5-fpm ./deploy.sh laddar om PHP-FPM (och därmed OPcache)
# innan sidan tas upp. Användaren måste då få köra systemctl reload via sudo utan lösenord.
#
# Läge, historik och databaskopior sparas i .deploy/ som inte är versionshanterad. Databasen kopieras
# före migrering: MariaDB och MySQL till .sql.gz med mariadb-dump, sqlite till .sqlite.gz som är hela
# databasfilen packad.
#
# Misslyckas ett steg stannar sidan i underhållsläge. Undersök felet och kör sedan
# ./deploy.sh igen (återställningspunkten behålls) eller ./deploy.sh rollback.

set -Eeuo pipefail

readonly REMOTE=origin
readonly BRANCH=main
readonly STATE_DIR=.deploy
readonly STATE_FILE="$STATE_DIR/state"
readonly HISTORY_FILE="$STATE_DIR/history.log"
readonly BACKUP_DIR="$STATE_DIR/backups"
readonly BACKUPS_TO_KEEP=10

CURRENT_STEP=""
SITE_IS_DOWN=0
ASSUME_YES=0
FROM_COMMIT=""
DB_DEFAULTS_FILE=""
DB_COPY_FILE=""
DB_DRIVER=""
DUMP_BIN=""

say() { printf '%s\n' "$*"; }
warn() { printf 'VARNING: %s\n' "$*" >&2; }
die() { printf 'FEL: %s\n' "$*" >&2; exit 1; }

step() {
	CURRENT_STEP="$*"
	printf '\n==> %s\n' "$*"
}

on_exit() {
	local status=$?

	[ -n "$DB_DEFAULTS_FILE" ] && rm -f "$DB_DEFAULTS_FILE"
	[ -n "$DB_COPY_FILE" ] && rm -f "$DB_COPY_FILE" "$DB_COPY_FILE-journal"

	if [ "$status" -ne 0 ] && [ "$SITE_IS_DOWN" -eq 1 ]; then
		printf '\nFEL: Misslyckades i steget: %s\n' "$CURRENT_STEP" >&2
		printf 'Sidan är kvar i underhållsläge. Undersök felet och kör sedan något av:\n' >&2
		printf '  ./deploy.sh           försök igen, t.ex. efter en rättning\n' >&2
		printf '  ./deploy.sh rollback  gå tillbaka till föregående version\n' >&2
		printf 'En migrering som avbröts halvvägs kan behöva rättas för hand. Den registreras inte\n' >&2
		printf 'som körd och backas därför inte av rollback.\n' >&2
	fi

	exit "$status"
}

confirm() {
	local answer=""

	[ "$ASSUME_YES" -eq 1 ] && return 0

	read -r -p "$1 [j/N] " answer || true
	case "$answer" in
		j|J|ja|Ja|JA|y|Y|yes) return 0 ;;
		*) die "Avbrutet, inget har ändrats." ;;
	esac
}

state_get() {
	[ -f "$STATE_FILE" ] || return 0
	sed -n "s/^$1=//p" "$STATE_FILE" | tail -n 1
}

# Senaste värdet för en nyckel gäller
state_set() {
	printf '%s=%s\n' "$1" "$2" >> "$STATE_FILE"
}

log_history() {
	printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" "$(id -un)" >> "$HISTORY_FILE"
}

# Kör PHP med appen uppstartad. Koden får inte innehålla enkla citattecken.
app_php() {
	php -d display_errors=stderr -r 'require "vendor/autoload.php"; $app = require "bootstrap/app.php"; $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap(); '"$1"
}

migration_count() {
	app_php 'echo Illuminate\Support\Facades\DB::table(config("database.migrations.table"))->count();'
}

last_migrations() {
	app_php 'foreach (Illuminate\Support\Facades\DB::table(config("database.migrations.table"))->orderByDesc("batch")->orderByDesc("migration")->limit('"$1"')->pluck("migration") as $name) { echo "  - $name\n"; }'
}

has_pending_migrations() {
	local status=0

	php artisan migrate:status --pending=2 > /dev/null || status=$?
	case "$status" in
		0) return 1 ;;
		2) return 0 ;;
		*) die "Kunde inte läsa migrationsstatus." ;;
	esac
}

# Den version som scriptet senast gjorde klar. Tomt om scriptet aldrig har kört klart.
deployed_version() {
	case "$(state_get status)" in
		done) state_get deployed_commit ;;
		rolled_back) state_get previous_commit ;;
	esac
}

die_code_changed_outside_script() {
	printf 'FEL: Koden på servern (%s) är inte den som scriptet senast driftsatte, troligen efter en\n' "$(git rev-parse --short HEAD)" >&2
	printf 'manuell git pull. Paket, frontend och migrationer kan därför saknas. Senaste kodbyten:\n\n' >&2
	git --no-pager reflog -n 5 >&2
	printf '\nAnge den senaste version som faktiskt var driftsatt, alltså raden före din första pull:\n' >&2
	printf '  ./deploy.sh --from <commit>\n' >&2
	printf 'Vet du inte vilken det är kör du ./deploy.sh --from HEAD, men då går deployen inte att backa.\n' >&2
	exit 1
}

check_environment() {
	local tool app_env

	[ "$(id -u)" -ne 0 ] || die "Kör inte som root, då blir filerna i storage/ och vendor/ fel ägda."
	[ -f artisan ] && [ -f .env ] || die "Hittar inte artisan och .env i $(pwd)."

	app_env=$(sed -n 's/^APP_ENV=//p' .env | tail -n 1 | tr -d "\"' \r")
	[ "$app_env" = production ] || die "APP_ENV är '$app_env'. Scriptet körs bara i produktion."

	for tool in git php composer npm gzip flock; do
		command -v "$tool" > /dev/null || die "$tool saknas på servern."
	done

	mkdir -p "$STATE_DIR"
	chmod 700 "$STATE_DIR"

	exec 9> "$STATE_DIR/lock"
	flock -n 9 || die "En annan deploy eller rollback körs redan."
}

# Tar reda på hur databasen ska kopieras, och att det går, innan sidan tas ner.
check_database() {
	DB_DRIVER=$(app_php 'echo config("database.connections." . config("database.default") . ".driver");')

	case "$DB_DRIVER" in
		sqlite) ;;
		mariadb|mysql)
			DUMP_BIN=$(command -v mariadb-dump || command -v mysqldump || true)
			[ -n "$DUMP_BIN" ] || die "Varken mariadb-dump eller mysqldump finns på servern."
			;;
		*) die "Databasen är '$DB_DRIVER'. Scriptet stöder bara sqlite, MariaDB och MySQL." ;;
	esac
}

check_clean_worktree() {
	[ -z "$(git status --porcelain --untracked-files=no)" ] \
		|| die "Det finns lokala ändringar i versionshanterade filer på servern. Rensa upp dem först."
}

dump_mariadb() {
	local database

	DB_DEFAULTS_FILE=$(mktemp "$STATE_DIR/client.XXXXXX")
	app_php '$c = config("database.connections." . config("database.default")); $e = fn ($v) => "\"" . addcslashes((string) $v, "\\\"") . "\""; echo "[client]\nuser=" . $e($c["username"]) . "\npassword=" . $e($c["password"]) . "\n"; echo empty($c["unix_socket"]) ? "host=" . $e($c["host"]) . "\nport=" . $e($c["port"]) . "\n" : "socket=" . $e($c["unix_socket"]) . "\n";' > "$DB_DEFAULTS_FILE"
	database=$(app_php 'echo config("database.connections." . config("database.default") . ".database");')

	"$DUMP_BIN" --defaults-extra-file="$DB_DEFAULTS_FILE" --single-transaction --quick --no-tablespaces "$database" \
		| gzip > "$1"

	rm -f "$DB_DEFAULTS_FILE"
	DB_DEFAULTS_FILE=""
}

# VACUUM INTO ger en hel kopia även om någon skriver samtidigt, och tar med det som bara finns i WAL-filen.
dump_sqlite() {
	DB_COPY_FILE=$(mktemp "$STATE_DIR/copy.XXXXXX")
	DB_COPY_TARGET="$PWD/$DB_COPY_FILE" app_php 'Illuminate\Support\Facades\DB::statement("VACUUM INTO ?", [getenv("DB_COPY_TARGET")]);'
	[ -s "$DB_COPY_FILE" ] || die "Kopian av databasen är tom."
	gzip -c "$DB_COPY_FILE" > "$1"

	rm -f "$DB_COPY_FILE"
	DB_COPY_FILE=""
}

backup_database() {
	local file

	# Vid en omkörning har kontrollen inte gjorts tidigare
	check_database
	mkdir -p "$BACKUP_DIR"

	file="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)-$(git rev-parse --short HEAD)"

	if [ "$DB_DRIVER" = sqlite ]; then
		file="$file.sqlite.gz"
		dump_sqlite "$file.tmp"
	else
		file="$file.sql.gz"
		dump_mariadb "$file.tmp"
	fi

	mv "$file.tmp" "$file"

	state_set backup_file "$file"
	say "Databaskopia sparad: $file"

	find "$BACKUP_DIR" -maxdepth 1 -type f \( -name '*.sql.gz' -o -name '*.sqlite.gz' \) -printf '%T@ %p\n' \
		| sort -rn | tail -n "+$((BACKUPS_TO_KEEP + 1))" | cut -d ' ' -f 2- | xargs -r rm -f --
}

take_site_down() {
	step "Underhållsläge"
	SITE_IS_DOWN=1
	# --render gör att besökare får en färdig sida utan att appen startas, så de
	# inte drabbas av 500-fel medan vendor/ byts ut.
	php artisan down --render="errors::503" --retry=60

	step "Rensar cachar"
	php artisan optimize:clear
}

install_dependencies() {
	step "Composer-paket"
	composer install --no-dev --prefer-dist --no-interaction --optimize-autoloader

	# Vite är en devDependency och måste installeras även i produktion
	step "Bygger frontend"
	npm ci --include=dev --no-audit --no-fund
	npm run build
}

bring_site_up() {
	step "Bygger om cachar"
	php artisan optimize

	# Efter optimize, så att köarbetarna startar om med de nya cacharna
	step "Startar om köarbetare och schemaläggare"
	php artisan queue:restart
	php artisan schedule:interrupt

	if [ -n "${PHP_FPM_SERVICE:-}" ]; then
		step "Laddar om $PHP_FPM_SERVICE"
		sudo -n systemctl reload "$PHP_FPM_SERVICE"
	fi

	step "Tar upp sidan"
	php artisan up
	SITE_IS_DOWN=0
}

health_check() {
	local url

	command -v curl > /dev/null || return 0

	url="$(app_php 'echo rtrim(config("app.url"), "/");')/up"
	if curl -fsS --max-time 15 -o /dev/null "$url"; then
		say "Hälsokontroll OK: $url"
	else
		warn "Hälsokontrollen mot $url misslyckades. Kontrollera sidan och storage/logs."
	fi
}

cmd_deploy() {
	local current_branch head target status deployed rollback_point resume=0 before

	check_environment
	check_clean_worktree

	step "Hämtar från $REMOTE/$BRANCH"
	git fetch --quiet "$REMOTE" "$BRANCH"

	head=$(git rev-parse HEAD)
	target=$(git rev-parse "$REMOTE/$BRANCH")
	status=$(state_get status)

	current_branch=$(git symbolic-ref --quiet --short HEAD || echo detached)
	[ "$current_branch" = "$BRANCH" ] || [ "$current_branch" = detached ] \
		|| die "Servern står på grenen $current_branch, väntade mig $BRANCH."
	git merge-base --is-ancestor "$BRANCH" "$target" \
		|| die "Lokala $BRANCH kan inte snabbspolas till $REMOTE/$BRANCH. Reda ut historiken för hand."

	case "$status" in
		rolling_back)
			die "En rollback avslutades inte. Kör ./deploy.sh rollback igen."
			;;
		in_progress)
			warn "Föregående deploy avslutades inte. Återställningspunkten ($(state_get previous_commit)) behålls."
			confirm "Köra deployen igen mot $(git rev-parse --short "$target")?"
			resume=1
			;;
		rolled_back)
			if [ "$(state_get rolled_back_from)" = "$target" ]; then
				warn "$REMOTE/$BRANCH pekar fortfarande på commiten som backades."
				confirm "Driftsätta $(git rev-parse --short "$target") igen?"
			fi
			;;
	esac

	rollback_point=$head

	if [ -n "$FROM_COMMIT" ]; then
		[ "$resume" -eq 0 ] || die "--from går inte att kombinera med en omkörning. Återställningspunkten är redan sparad."
		rollback_point=$(git rev-parse --verify --quiet "$FROM_COMMIT^{commit}") || die "Hittar inte commiten $FROM_COMMIT."
		git merge-base --is-ancestor "$rollback_point" "$target" || die "$FROM_COMMIT är inte en tidigare version av $REMOTE/$BRANCH."
	elif [ "$resume" -eq 0 ]; then
		deployed=$(deployed_version)

		if [ "$head" = "$target" ] && [ "$head" = "$deployed" ]; then
			say "Servern kör redan senaste versionen ($(git rev-parse --short HEAD)). Inget att göra."
			return 0
		fi

		if [ "$head" = "$target" ] || { [ -n "$deployed" ] && [ "$head" != "$deployed" ]; }; then
			die_code_changed_outside_script
		fi
	fi

	if [ "$rollback_point" != "$target" ]; then
		say "Nytt sedan återställningspunkten:"
		git --no-pager log --oneline "$rollback_point..$target"
	fi

	if [ "$resume" -eq 0 ]; then
		check_database
		before=$(migration_count)
		{
			printf 'status=in_progress\n'
			printf 'previous_commit=%s\n' "$rollback_point"
			printf 'migrations_before=%s\n' "$before"
		} > "$STATE_FILE"
	fi
	state_set deployed_commit "$target"

	take_site_down

	step "Uppdaterar koden"
	git checkout --quiet "$BRANCH"
	git merge --quiet --ff-only "$target"

	install_dependencies

	step "Migrerar databasen"
	if has_pending_migrations; then
		# Vid en omkörning finns redan en dump från innan något ändrades
		if [ -z "$(state_get backup_file)" ]; then
			backup_database
		fi
		php artisan migrate --force
	else
		say "Inga nya migrationer."
	fi

	php artisan storage:link

	bring_site_up
	health_check

	state_set status done
	log_history deploy "$(state_get previous_commit) -> $target"

	printf '\nKlart: %s är driftsatt. Backa med ./deploy.sh rollback\n' "$(git rev-parse --short HEAD)"
}

cmd_rollback() {
	local status previous deployed before steps backup

	check_environment

	status=$(state_get status)
	previous=$(state_get previous_commit)
	deployed=$(state_get deployed_commit)
	before=$(state_get migrations_before)
	backup=$(state_get backup_file)

	[ -n "$status" ] && [ -n "$previous" ] && [ -n "$before" ] \
		|| die "Det finns ingen sparad deploy att backa."
	[ "$status" != rolled_back ] \
		|| die "Senaste deployen är redan backad. Det går bara att backa ett steg med scriptet."
	[ "$previous" != "$deployed" ] \
		|| die "Deployen kördes med --from HEAD, så det finns ingen tidigare version att backa till."
	git cat-file -e "$previous^{commit}" || die "Commiten $previous finns inte längre."

	check_clean_worktree

	# Efter en deploy som fallerade i Composer-steget kan vendor/ vara trasig
	if ! php artisan --version > /dev/null 2>&1; then
		step "Reparerar vendor/ för nuvarande version"
		SITE_IS_DOWN=1
		composer install --no-dev --prefer-dist --no-interaction --optimize-autoloader
	fi

	# Antalet räknas fram i stället för att använda senaste batchen. Annars skulle en
	# deploy utan migrationer backa migrationerna från deployen före.
	steps=$(( $(migration_count) - before ))
	[ "$steps" -ge 0 ] || die "Färre migrationer körda än före deployen. Backa databasen för hand."

	say "Backar till commit $(git rev-parse --short "$previous") från $(git rev-parse --short HEAD)."
	if [ "$steps" -gt 0 ]; then
		say "Dessa migrationer backas:"
		last_migrations "$steps"
		say "Data i kolumner och tabeller som tas bort går förlorad, inklusive sådant som skrivits sedan deployen."
		[ -n "$backup" ] && say "Dump från före migreringen: $backup"
	else
		say "Inga migrationer behöver backas."
	fi
	confirm "Fortsätta?"

	state_set status rolling_back

	take_site_down

	# Måste göras före kodbytet: down() finns bara i migrationsfilerna i den nya koden
	if [ "$steps" -gt 0 ]; then
		step "Backar $steps migrationer"
		php artisan migrate:rollback --force --step="$steps"
	fi

	# Detached HEAD gör att main ligger kvar orörd. Nästa deploy går tillbaka till den.
	step "Återställer koden"
	git checkout --quiet --detach "$previous"

	install_dependencies
	bring_site_up
	health_check

	state_set status rolled_back
	state_set rolled_back_from "$deployed"
	log_history rollback "$deployed -> $previous"

	printf '\nKlart: servern kör %s igen.\n' "$(git rev-parse --short HEAD)"
	if [ -n "$backup" ] && [ "$steps" -gt 0 ]; then
		say "Dumpen finns kvar om data behöver återställas: $backup"
	fi
	say "Rätta eller reverta felet i $BRANCH innan nästa deploy."

	# Den återställda versionen kan vara äldre än det här scriptet
	if [ ! -f deploy.sh ]; then
		warn "Den här versionen saknar deploy.sh. När felet är rättat kör du:"
		warn "  git checkout $BRANCH && git pull --ff-only && ./deploy.sh --from $(git rev-parse --short HEAD)"
	fi
}

usage() {
	sed -n '3,8p' "$0" | sed 's/^# \{0,1\}//'
}

main() {
	local command=deploy

	cd "$(dirname "$(readlink -f "$0")")"

	while [ "$#" -gt 0 ]; do
		case "$1" in
			deploy|rollback) command=$1 ;;
			-y|--yes) ASSUME_YES=1 ;;
			--from)
				[ "$#" -ge 2 ] || die "--from kräver en commit."
				FROM_COMMIT=$2
				shift
				;;
			-h|--help) usage; return 0 ;;
			*) usage >&2; die "Okänt argument: $1" ;;
		esac
		shift
	done

	trap on_exit EXIT
	trap 'exit 130' INT TERM

	"cmd_$command"
}

# Allt ligger i funktioner och raden nedan läses i ett svep, eftersom git kan byta ut
# den här filen medan scriptet körs.
main "$@"; exit $?
