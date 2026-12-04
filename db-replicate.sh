#!/usr/bin/env bash
#
# Replikerar produktionsdatabasen till den lokala utvecklingsdatabasen, för att kunna återskapa
# och verifiera fel som upptäckts i produktion.
#
# Körs i projektroten på utvecklingsdatorn (inte i Sail-containern):
#
#   ./db-replicate.sh          frågar innan den lokala databasen ersätts
#   ./db-replicate.sh --yes    utan fråga
#
# DB_CONNECTION i .env avgör hur kopieringen går till:
#
#   sqlite    Databasfilen ersätts. PHP körs i Sail om containern är igång, annars på datorn.
#   mariadb   Databasen i Sails MariaDB-container ersätts (DB_HOST=mariadb). Sail måste vara igång.
#
# Produktionen måste ha samma slags databas (MySQL räknas som MariaDB), annars avbryts skriptet.
#
# Skriptet vägrar köra om .env inte anger APP_ENV=local och APP_DEBUG=true, och om produktionen inte
# har APP_ENV=production. Det ansluter till produktionsservern med SSH och använder databasuppgifterna
# som produktionens Laravel läser. Innehållet i produktionen ändras inte: MariaDB dumpas i en
# transaktion (--single-transaction, lösenordet skickas i dumpens miljö, aldrig på kommandoraden) och
# sqlite kopieras med VACUUM INTO, som ger en hel kopia även medan appen skriver. Sqlite-kopian läggs
# i en tillfällig katalog på servern och tas bort direkt efteråt.
#
# Inställningar i den lokala .env (eller som miljövariabler):
#
#   PRODUCTION_SSH=user@example.com        SSH-mål, användaren måste kunna läsa .env i produktion
#   PRODUCTION_PATH=/var/www/example.com   projektroten i produktion
#   PRODUCTION_PHP=php8.5                  PHP på servern (valfritt, standard php)
#
# Dumpen hämtas först till en tillfällig katalog och kontrolleras. Sedan frågar skriptet om den
# lokala databasen ska ersättas.
#
# Innan något raderas säkerhetskopieras den lokala databasen till .deploy/backups/local-*.sqlite.gz
# eller local-*.sql.gz. Misslyckas kopian avbryts skriptet och den lokala databasen är orörd. De 5
# senaste sparas. Skriptet skriver ut kommandot som läser in kopian igen.
#
# Därefter ersätts den lokala databasen. Sessioner, cache och köade jobb töms (så att produktionens
# jobb aldrig körs lokalt), och lokala migreringar som saknas i produktion körs.
# Uppladdade filer kopieras inte.
#
# Databasen kan innehålla personuppgifter. Den tillfälliga dumpen tas bort när skriptet
# avslutas, men säkerhetskopiorna ligger kvar. De kan bara läsas av dig.

set -Eeuo pipefail

cd "$(dirname "$(readlink -f "$0")")"

SAIL="vendor/bin/sail"
TRANSIENT_TABLES=(sessions cache cache_locks jobs job_batches)
BACKUP_DIR=".deploy/backups"
BACKUPS_TO_KEEP=5

stage="kontroller"
backup=""
workdir=""
artisan=("$SAIL" artisan)
local_php=()

log() {
	printf '\n==> %s\n' "$1"
}

fail() {
	printf '\nFEL: %s\n' "$1" >&2
	exit 1
}

# Kommandot som läser in säkerhetskopian igen.
print_restore() {
	[[ -n "$backup" ]] || return 0

	printf 'Säkerhetskopia av den tidigare lokala databasen: %s\nLäs in den igen med:\n' "$backup"

	if [[ "$driver" == "sqlite" ]]; then
		printf '  rm -f %q %q %q && gunzip -c %s > %q\n' "$database-wal" "$database-shm" "$database-journal" "$backup" "$database"
	else
		printf "  gunzip -c %s | %s exec -T mariadb sh -c 'MYSQL_PWD=\"\${MARIADB_ROOT_PASSWORD:-\$MYSQL_ROOT_PASSWORD}\" exec mariadb -uroot \"%s\"'\n" "$backup" "$SAIL" "$database"
	fi
}

# Kör ett klientprogram i containern som root. Lösenordet finns redan i containerns miljö.
local_client() {
	"$SAIL" exec -T mariadb sh -c 'program="$1"; shift; MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}" exec "$program" -uroot --default-character-set=utf8mb4 "$@"' sh "$@"
}

# Läser SQL från stdin.
local_mariadb() {
	local_client mariadb "$@"
}

# Kör en SQL-sats utan att röra skriptets stdin.
local_query() {
	local_client mariadb -N -e "$1" < /dev/null
}

# Kör PHP-kod lokalt, med resten av argumenten i $argv[1] och framåt.
run_php() {
	local code="$1"
	shift
	"${local_php[@]}" -d display_errors=stderr -r "$code" -- "$@" < /dev/null
}

# Sökvägen till den lokala sqlite-filen enligt appen, relativ till projektroten om den ligger där
# (så att den gäller både på datorn och i Sail-containern).
sqlite_path() {
	run_php '
		require "vendor/autoload.php";
		$app = require "bootstrap/app.php";
		$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
		$connection = Illuminate\Support\Facades\DB::connection();
		$path = (string) $connection->getConfig("database");
		if ($connection->getDriverName() !== "sqlite" || $path === "" || str_contains($path, ":memory:") || str_contains($path, "mode=memory") || str_starts_with($path, "file:")) {
			fwrite(STDERR, "Appen använder ingen sqlite-fil. Kontrollera DB_CONNECTION och DB_DATABASE, och kör artisan config:clear.\n");
			exit(1);
		}
		$path = realpath($path) ?: realpath(base_path($path)) ?: (str_starts_with($path, "/") ? $path : base_path($path));
		$root = realpath(base_path()) . "/";
		echo str_starts_with($path, $root) ? substr($path, strlen($root)) : $path;
	'
}

# Skriver en hel kopia av en sqlite-fil, inklusive det som ännu bara finns i dess WAL-fil.
sqlite_copy() {
	run_php '
		$pdo = new PDO("sqlite:" . $argv[1], null, null, [PDO::ATTR_TIMEOUT => 30]);
		$pdo->prepare("VACUUM INTO ?")->execute([$argv[2]]);
	' "$1" "$2"
}

sqlite_check() {
	run_php '
		$result = (new PDO("sqlite:" . $argv[1]))->query("PRAGMA integrity_check")->fetchColumn();
		if ($result !== "ok") {
			fwrite(STDERR, $result . "\n");
			exit(1);
		}
	' "$1"
}

# Tömmer de tabeller som finns av dem som anges efter filnamnet.
sqlite_clear_tables() {
	run_php '
		$pdo = new PDO("sqlite:" . $argv[1]);
		$query = $pdo->prepare("SELECT name FROM sqlite_master WHERE type = ?");
		$query->execute(["table"]);
		$tables = $query->fetchAll(PDO::FETCH_COLUMN);
		foreach (array_intersect(array_slice($argv, 2), $tables) as $table) {
			$pdo->exec("DELETE FROM \"$table\"");
		}
		$pdo->exec("VACUUM");
	' "$@"
}

cleanup() {
	if [[ -n "$workdir" ]]; then
		rm -rf "$workdir"
	fi
}

env_value() {
	sed -n "s/^$1=//p" .env | tail -n 1 | tr -d '"'"'"' \r'
}

on_error() {
	local status=$?

	# Underprocesser ärver fällan. Bara huvudprocessen skriver ut felet.
	[[ "$BASHPID" == "$$" ]] || exit "$status"

	if [[ "$stage" == "import" ]]; then
		printf '\nReplikeringen avbröts under inläsningen (status %s). Den lokala databasen är ofullständig; kör skriptet igen eller läs in säkerhetskopian.\n' "$status" >&2
		print_restore >&2
	elif [[ "$stage" == "migrering" ]]; then
		printf '\nDatabasen är inläst, men de lokala migreringarna misslyckades (status %s). Rätta felet och kör %s migrate.\n' "$status" "${artisan[*]}" >&2
		print_restore >&2
	else
		printf '\nReplikeringen avbröts (status %s). Den lokala databasen är orörd.\n' "$status" >&2
	fi

	exit "$status"
}

trap on_error ERR
trap cleanup EXIT

assume_yes=false

for argument in "$@"; do
	case "$argument" in
		--yes | -y) assume_yes=true ;;
		--help | -h)
			sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		*) fail "Okänt argument: $argument (se --help)." ;;
	esac
done

log "Kontrollerar den lokala miljön"

[[ -f .env ]] || fail ".env saknas."
[[ "$(env_value APP_ENV)" == "local" ]] || fail "Skriptet kan bara köras lokalt (APP_ENV=local i .env)."
[[ "$(env_value APP_DEBUG)" == "true" ]] || fail "Skriptet kräver APP_DEBUG=true i .env."

# Samma standard som config/database.php.
driver="$(env_value DB_CONNECTION)"
driver="${driver:-sqlite}"

production_ssh="${PRODUCTION_SSH:-$(env_value PRODUCTION_SSH)}"
production_path="${PRODUCTION_PATH:-$(env_value PRODUCTION_PATH)}"
production_php="${PRODUCTION_PHP:-$(env_value PRODUCTION_PHP)}"
production_php="${production_php:-php}"
[[ -n "$production_ssh" ]] || fail "Ange PRODUCTION_SSH i .env, till exempel user@example.com."
[[ -n "$production_path" ]] || fail "Ange PRODUCTION_PATH i .env, projektroten på produktionsservern."

case "$driver" in
	sqlite)
		[[ -f vendor/autoload.php ]] || fail "vendor/ saknas. Kör composer install först."

		app_service="${APP_SERVICE:-$(env_value APP_SERVICE)}"
		sail_php=("$SAIL" exec -T -u sail "${app_service:-laravel.test}" php)

		if [[ -x "$SAIL" ]] && "${sail_php[@]}" -r 'exit(0);' < /dev/null > /dev/null 2>&1; then
			local_php=("${sail_php[@]}")
		elif command -v php > /dev/null; then
			local_php=(php)
			artisan=(php artisan)
		else
			fail "PHP saknas på datorn och Sail körs inte. Starta Sail med $SAIL up -d."
		fi

		run_php 'exit(extension_loaded("pdo_sqlite") ? 0 : 1);' || fail "PHP saknar tillägget pdo_sqlite."

		database="$(sqlite_path)"
		# Är filen en symbolisk länk ska målet ersättas, inte länken.
		[[ ! -L "$database" ]] || database="$(readlink -f "$database")"
		[[ -d "$(dirname "$database")" ]] || fail "Katalogen för databasfilen $database finns inte."
		extension="sqlite.gz"
		;;
	mariadb)
		[[ "$(env_value DB_HOST)" == "mariadb" ]] || fail "Den lokala databasen ska vara Sails (DB_HOST=mariadb i .env)."
		[[ -x "$SAIL" ]] || fail "$SAIL saknas. Kör composer install först."

		database="$(env_value DB_DATABASE)"
		[[ "$database" =~ ^[A-Za-z0-9_]+$ ]] || fail "DB_DATABASE i .env är tomt eller innehåller otillåtna tecken."
		[[ "$database" != "testing" ]] || fail "Testdatabasen kan inte ersättas med produktionens data."
		"$SAIL" exec -T mariadb true < /dev/null 2>/dev/null || fail "Sails MariaDB-container körs inte. Starta den med $SAIL up -d."
		extension="sql.gz"
		;;
	*) fail "Skriptet stöder sqlite och mariadb, men DB_CONNECTION i .env är $driver." ;;
esac

# Ligger i projektet så att även Sail-containern når filerna.
mkdir -p "$BACKUP_DIR"
chmod 700 "$(dirname "$BACKUP_DIR")" "$BACKUP_DIR"
workdir="$(mktemp -d "$(dirname "$BACKUP_DIR")/replicate.XXXXXX")"
dump="$workdir/production.$extension"

log "Hämtar databasen från produktionen ($driver)"

# Fjärrskriptet låter produktionens Laravel läsa databasuppgifterna (samma tolkning av .env som
# appen, och den cachade konfigurationen om den finns) och skriver dumpen komprimerad till stdout.
# Lösenordet når dumpen via MYSQL_PWD i dess egen miljö, aldrig via argumenten.
ssh -o BatchMode=yes "$production_ssh" "bash -s -- $(printf '%q' "$production_path") $(printf '%q' "$production_php") $driver" > "$dump" <<'REMOTE'
set -Eeuo pipefail

cd "$1" || { echo "Projektroten $1 finns inte på servern." >&2; exit 1; }
php="$2"
local_driver="$3"

command -v "$php" >/dev/null || { echo "$php saknas på servern." >&2; exit 1; }

# Drivrutin, databas, användare, lösenord, värd, port och socket, avgränsade med NUL.
read_config() {
	"$php" -r "$(cat <<'PHP'
require 'vendor/autoload.php';
$app = require 'bootstrap/app.php';
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();

if (! $app->environment('production')) {
	fwrite(STDERR, getcwd() . " är ingen produktionsinstallation (APP_ENV är inte production).\n");
	exit(1);
}

$connection = config('database.connections.' . config('database.default'));

echo $connection['driver'], "\0";

foreach (['database', 'username', 'password', 'host', 'port', 'unix_socket'] as $key) {
	echo (string) ($connection[$key] ?? ''), "\0";
}
PHP
)"
}

mapfile -d '' -t config < <(read_config)
[[ ${#config[@]} -eq 7 ]] || { echo "Kunde inte läsa databasuppgifterna i produktionen." >&2; exit 1; }

driver="${config[0]}"
[[ "$driver" != "mysql" ]] || driver="mariadb"

if [[ "$driver" != "$local_driver" ]]; then
	echo "Produktionen använder ${config[0]} men den lokala miljön $local_driver. Ställ in samma slags databas i den lokala .env." >&2
	exit 1
fi

if [[ "$driver" == "sqlite" ]]; then
	copy_dir="$(umask 077 && mktemp -d)"
	trap 'rm -rf "$copy_dir"' EXIT
	trap 'exit 1' HUP INT TERM PIPE

	# Laravel öppnar databasen, så sökvägen tolkas som i appen.
	"$php" -d display_errors=stderr -r '
		require "vendor/autoload.php";
		$app = require "bootstrap/app.php";
		$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
		Illuminate\Support\Facades\DB::statement("VACUUM INTO ?", [$argv[1]]);
	' -- "$copy_dir/copy.sqlite" < /dev/null >&2

	gzip -c "$copy_dir/copy.sqlite"
	exit 0
fi

dump_command="$(command -v mariadb-dump || command -v mysqldump)" || { echo "mariadb-dump saknas på servern." >&2; exit 1; }

connection=(--user="${config[2]}")

if [[ -n "${config[6]}" ]]; then
	connection+=(--socket="${config[6]}")
else
	connection+=(--host="${config[4]}" --port="${config[5]}")
fi

MYSQL_PWD="${config[3]}" "$dump_command" "${connection[@]}" \
	--single-transaction --quick --hex-blob --no-tablespaces --default-character-set=utf8mb4 \
	"${config[1]}" | gzip
REMOTE

gzip -t "$dump" || fail "Dumpen är skadad. Den lokala databasen är orörd."

if [[ "$driver" == "sqlite" ]]; then
	staged="$workdir/production.sqlite"
	(umask 077 && gunzip -c "$dump" > "$staged")
	[[ -s "$staged" ]] || fail "Kopian är tom. Den lokala databasen är orörd."
	sqlite_check "$staged" || fail "Kopian är skadad. Den lokala databasen är orörd."
else
	gunzip -c "$dump" | tail -n 1 | grep -q 'Dump completed' || fail "Dumpen är ofullständig. Den lokala databasen är orörd."
fi

printf 'Hämtade %s komprimerat.\n' "$(du -h "$dump" | cut -f1)"

table_exists() {
	local_query "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$1' AND table_name = '$2';"
}

# Den lokala databasen finns och kan säkerhetskopieras.
database_exists() {
	if [[ "$driver" == "sqlite" ]]; then
		[[ -e "$database" ]]
	else
		[[ "$(local_query "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = '$database';")" == "1" ]]
	fi
}

# Skriver en kontrollerad, komprimerad kopia av den lokala databasen till filen $1.
dump_local() {
	if [[ "$driver" == "sqlite" ]]; then
		sqlite_copy "$database" "$workdir/local.sqlite"
		sqlite_check "$workdir/local.sqlite" || fail "Säkerhetskopian är skadad. Den lokala databasen är orörd."
		(umask 077 && gzip -c "$workdir/local.sqlite" > "$1")
	else
		(umask 077 && local_client mariadb-dump --single-transaction --quick --hex-blob --routines --triggers "$database" < /dev/null | gzip > "$1")
		gunzip -c "$1" | tail -n 1 | grep -q 'Dump completed' || fail "Säkerhetskopian är ofullständig. Den lokala databasen är orörd."
	fi

	gzip -t "$1" || fail "Säkerhetskopian är skadad. Den lokala databasen är orörd."
}

if [[ "$assume_yes" != true ]]; then
	printf '\nDen lokala databasen "%s" säkerhetskopieras och ersätts sedan helt med produktionens databas från %s.\n' "$database" "$production_ssh"
	read -r -p "Skriv \"$(basename "$database")\" för att fortsätta: " answer || true
	[[ "$answer" == "$(basename "$database")" ]] || fail "Avbrutet. Ingenting är ändrat."
fi

if database_exists; then
	log "Säkerhetskopierar den lokala databasen"

	# Filen får sitt riktiga namn först när den är kontrollerad, så en halv kopia aldrig ser hel ut.
	backup_file="$BACKUP_DIR/local-$(date +%Y%m%d-%H%M%S).$extension"
	dump_local "$workdir/local.gz"
	mv "$workdir/local.gz" "$backup_file"
	backup="$backup_file"

	printf 'Sparad som %s (%s).\n' "$backup" "$(du -h "$backup" | cut -f1)"

	# Bara skriptets egna kopior gallras, inte deploy.sh:s.
	find "$BACKUP_DIR" -maxdepth 1 -type f \( -name 'local-*.sql.gz' -o -name 'local-*.sqlite.gz' \) | sort -r | tail -n "+$((BACKUPS_TO_KEEP + 1))" | xargs -r rm -f --
fi

log "Ersätter den lokala databasen \"$database\" och tömmer sessioner, cache och köade jobb"

if [[ "$driver" == "sqlite" ]]; then
	# Allt görs klart i kopian, så att själva bytet bara är en flytt.
	sqlite_clear_tables "$staged" "${TRANSIENT_TABLES[@]}"

	if [[ -e "$database" ]]; then
		chmod --reference="$database" "$staged"
	else
		chmod 644 "$staged"
	fi

	stage="import"

	# En kvarlämnad WAL-fil hör till den gamla databasen och skulle skada den nya.
	rm -f -- "$database-wal" "$database-shm" "$database-journal"
	mv -f -- "$staged" "$database"
else
	stage="import"

	local_query "DROP DATABASE IF EXISTS \`$database\`; CREATE DATABASE \`$database\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
	gunzip -c "$dump" | local_mariadb "$database"

	for table in "${TRANSIENT_TABLES[@]}"; do
		if [[ "$(table_exists "$database" "$table")" == "1" ]]; then
			local_query "DELETE FROM \`$database\`.\`$table\`;"
		fi
	done
fi

log "Kör lokala migreringar"

stage="migrering"

"${artisan[@]}" migrate --no-interaction

log "Klart"
printf 'Den lokala databasen "%s" är en kopia av produktionen. Uppladdade filer är inte kopierade.\n' "$database"
printf 'Inloggning sker med produktionens lösenord. Databasen kan innehålla riktiga mailadresser. Mail skickas lokalt med MAIL_MAILER=%s, MAIL_HOST=%s.\n' "$(env_value MAIL_MAILER)" "$(env_value MAIL_HOST)"

if [[ "$driver" == "sqlite" ]] && git ls-files --cached --others --exclude-standard -- "$database" 2>/dev/null | grep -q .; then
	printf 'VARNING: %s ignoreras inte av git och innehåller nu produktionens data. Lägg till filen i .gitignore.\n' "$database" >&2
fi

print_restore
