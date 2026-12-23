#!/usr/bin/env bash
# Clones a Coolify environment for a pull request, or removes the clone.
set -euo pipefail

: "${COOLIFY_URL:?}" "${COOLIFY_TOKEN:?}" "${COOLIFY_PROJECT_UUID:?}" "${COOLIFY_DESTINATION_UUID:?}" "${PREVIEW_DOMAIN:?}"
[[ ${PR_NUMBER:?} =~ ^[0-9]+$ ]] || { echo "Invalid pull request number" >&2; exit 1; }

preview="preview-$PR_NUMBER"
# Renamed to $preview once complete, so an interrupted setup is never mistaken for a preview.
setup="$preview-setup"
project="projects/$COOLIFY_PROJECT_UUID"
source_environment=${COOLIFY_SOURCE_ENVIRONMENT:-stage}
# Name suffix of an idle clone of a source application that is attached to the volumes of that application.
helper=-volume-source
poll_seconds=${POLL_SECONDS:-10}
created=()
# jq function that applies $replacements, longest text first, since a domain can be part of another one.
replace=$(cat <<'JQ'
def replace: reduce ($replacements | sort_by(-(.[0] | length)))[] as [$old, $new] (.; split($old) | join($new));
JQ
)

api() {
	local method=$1 path=$2 body=${3:-} response options=(--fail-with-body)
	# Only reads are retried: a repeated clone would create a second resource.
	# Without --fail-with-body, since the body of a failed attempt would precede the retried one.
	[[ $method == GET ]] && options=(--fail --retry 5)
	[[ $body ]] && options+=(--json "$body")
	response=$(curl --silent --show-error --max-time 60 --request "$method" \
		--header "Authorization: Bearer $COOLIFY_TOKEN" --header 'Accept: application/json' \
		"${options[@]}" "${COOLIFY_URL%/}/api/v1/$path") || { echo "$method $path failed: $response" >&2; return 1; }
	printf '%s\n' "$response"
}

environment_uuid() {
	api GET "$project/environments" | jq -r --arg name "$1" '.[] | select(.name == $name) | .uuid'
}

# Usage: resources <environment json>; prints "<applications|databases> <uuid> <name>" lines.
resources() {
	jq -r '((.postgresqls + .mysqls + .mariadbs + .redis)[] | "databases \(.uuid) \(.name)"),
		(.applications[] | "applications \(.uuid) \(.name)")' <<<"$1"
}

# Usage: wait_for <path> <jq filter> <success pattern> <failure pattern>
wait_for() {
	local value
	for _ in {1..180}; do
		value=$(api GET "$1" | jq -r "$2")
		[[ $value =~ ^($3)$ ]] && return
		[[ $value =~ ^($4)$ ]] && break
		sleep "$poll_seconds"
	done
	echo "$1 ended as '$value'" >&2
	return 1
}

# Usage: deletion <applications|databases> <uuid> <name>
deletion() {
	local volumes=true
	# Deleting the helper with its volumes would delete those of the source.
	[[ $3 == *"$helper" ]] && volumes=false
	# Docker cleanup is server-wide and would also prune images of other environments.
	echo "$1/$2?delete_volumes=$volumes&docker_cleanup=false"
}

remove() {
	local environment_name environment details list kind uuid name
	for environment_name in "$preview" "$setup"; do
		environment=$(environment_uuid "$environment_name")
		[[ $environment ]] || continue
		details=$(api GET "$project/$environment")
		list=$(resources "$details")
		while read -r kind uuid name; do
			[[ $uuid ]] || continue
			api DELETE "$(deletion "$kind" "$uuid" "$name")" >/dev/null
		done <<<"$list"
		api DELETE "$project/environments/$environment" >/dev/null
	done
}

rollback() {
	echo "Setup failed, removing $preview" >&2
	local path
	for path in "${created[@]}"; do
		api DELETE "$path" >/dev/null || true
	done
	api DELETE "$project/environments/$setup" >/dev/null || true
	exit 1
}

# Usage: preview_name <name>; project-stage-queue becomes project-preview-1-queue, other names get a prefix.
preview_name() {
	if [[ $1 == *"-$source_environment-"* ]]; then
		echo "${1/"-$source_environment-"/"-$preview-"}"
	else
		echo "$preview-$1"
	fi
}

# Usage: clone <applications|databases> <source uuid> <name> [copy volumes]; sets $uuid.
# Clones start out in the source environment, so their names must differ from those of the originals.
clone() {
	uuid=$(api POST "$1/$2/clone" "$(jq -n --arg destination "$COOLIFY_DESTINATION_UUID" --arg name "$3" \
		--argjson volumes "${4:-false}" '{destination_uuid: $destination, name: $name, clone_volumes: $volumes}')" | jq -er .uuid)
	created+=("$(deletion "$1" "$uuid" "$3")")
	# A clone with volumes comes from the helper, which already is in the setup environment.
	[[ ${4:-} ]] && return
	api POST "$1/$uuid/move" "$(jq -n --arg environment "$environment" '{environment_uuid: $environment}')" >/dev/null
}

# Usage: mount <application uuid> <mount path> <volume>
mount() {
	local storage
	storage=$(api GET "applications/$1/storages" |
		jq -er --arg path "$2" '.persistent_storages[] | select(.mount_path == $path) | .uuid')
	api PATCH "applications/$1/storages" "$(jq -n --arg uuid "$storage" --arg name "$3" \
		'{type: "persistent", uuid: $uuid, name: $name}')" >/dev/null
}

# Usage: check <environment json>; fails if a preview would miss or share something of the source.
check() {
	local problems list kind uuid name
	problems=$(jq -r '
		(.postgresqls + .mysqls + .mariadbs + .redis) as $databases |
		((.services + .mongodbs)[] | "\(.name): this type of resource is not supported"),
		(.applications[] | select(.build_pack == "dockercompose") | "\(.name): Docker Compose is not supported"),
		(($databases + .applications)[] | select(.is_public or .ports_mappings) | "\(.name): the public port is already in use"),
		($databases[] | select(.internal_db_url // "" | test("://[^:]*:[a-zA-Z0-9]{16,}@") | not)
			| "\(.name): the password is not readable, or not 16 or more letters and digits"),
		([.applications[].fqdn // empty | split(",")[] | capture("://(?<label>[^./:]+)").label] | group_by(.)[] | select(length > 1)
			| "\(.[0]): several domains start with this label")' <<<"$1")
	list=$(resources "$1")
	while read -r kind uuid name; do
		problems+=$(api GET "$kind/$uuid/storages" | jq -r --arg name "$name" '
			select((.file_storages | length > 0) or any(.persistent_storages[]; .host_path))
			| "\n\($name): only volumes are supported as storages"')
		[[ $kind == applications ]] || continue
		problems+=$(api GET "applications/$uuid/envs" | jq -r --arg name "$name" '
			.[] | select(.is_preview | not)
			| select(.is_shown_once or (has("value") | not) or (.value // "" | test("\\{\\{ *environment\\.")))
			| "\n\($name): \(.key) is locked, not readable or refers to a variable of the environment"')
	done <<<"$list"
	[[ -z $problems ]] || { printf 'Cannot clone %s:\n%s\n' "$source_environment" "$problems" >&2; return 1; }
}

# Usage: back_up <database uuid>; sets $dump.
back_up() {
	local backup executions previous
	backup=$(api GET "databases/$1/backups" | jq -er '.[0].uuid') || { echo "Database $1 has no backup schedule" >&2; return 1; }
	executions="databases/$1/backups/$backup/executions"
	previous=$(api GET "$executions" | jq -r '.executions | max_by(.created_at) | .uuid')
	api PATCH "databases/$1/backups/$backup" '{"backup_now": true}' >/dev/null
	wait_for "$executions" ".executions | max_by(.created_at) | if .uuid == \"$previous\" then \"waiting\" else .status end" success failed
	dump=$(api GET "$executions" | jq -er '.executions | map(select(.status == "success")) | max_by(.created_at) | .filename')
}

# Usage: clone_database <uuid> <name>; sets $uuid and extends $replacements.
clone_database() {
	local details backups backup
	details=$(jq --arg uuid "$1" '(.postgresqls + .mysqls + .mariadbs + .redis)[] | select(.uuid == $uuid)' <<<"$source")
	clone databases "$1" "$(preview_name "$2")"
	api PATCH "databases/$uuid" "$(jq --arg password "$password" '{
		"standalone-postgresql": "postgres_password", "standalone-mysql": "mysql_password",
		"standalone-mariadb": "mariadb_password", "standalone-redis": "redis_password"
	}[.database_type] as $field | {($field): $password}' <<<"$details")" >/dev/null
	replacements=$(jq --argjson database "$details" --arg uuid "$uuid" --arg password "$password" '. + [
		[$database.uuid, $uuid], [($database.internal_db_url | capture("://[^:]*:(?<old>[^@]+)@").old), $password]
	]' <<<"$replacements")

	# The clone inherits the backup schedules.
	[[ ${dumps[$1]:-} ]] || return 0
	backups=$(api GET "databases/$uuid/backups" | jq -r '.[].uuid')
	for backup in $backups; do
		api DELETE "databases/$uuid/backups/$backup" >/dev/null
	done
}

# Usage: clone_application <uuid> <name>; extends $volumes.
clone_application() {
	local storages path volume name copy='' helper_uuid variables settings
	name=$(preview_name "$2")
	storages=$(api GET "applications/$1/storages" | jq -r '.persistent_storages[] | "\(.mount_path) \(.name)"')
	while read -r path volume; do
		[[ -z $volume || ${volumes[$volume]:-} ]] || copy=true
	done <<<"$storages"

	if [[ $copy ]]; then
		# Coolify stops and redeploys a running application to copy its volumes, so an idle helper stands in for it.
		clone applications "$1" "$name$helper"; helper_uuid=$uuid
		# GitHub events must not start the helper on the volumes of the source.
		api PATCH "applications/$helper_uuid" '{"is_auto_deploy_enabled": false, "is_preview_deployments_enabled": false}' >/dev/null
		while read -r path volume; do
			mount "$helper_uuid" "$path" "$volume"
		done <<<"$storages"
		clone applications "$helper_uuid" "$name" true
		api DELETE "$(deletion applications "$helper_uuid" "$name$helper")" >/dev/null
	else
		clone applications "$1" "$name"
	fi

	# Applications that share a volume in the source share its copy.
	# shortcut: an application with shared and own volumes leaves an unused copy behind, clean up if that gets large.
	while read -r path volume; do
		[[ $volume ]] || continue
		if [[ ${volumes[$volume]:-} ]]; then
			mount "$uuid" "$path" "${volumes[$volume]}"
		else
			volumes[$volume]=$(api GET "applications/$uuid/storages" |
				jq -er --arg path "$path" '.persistent_storages[] | select(.mount_path == $path) | .name')
		fi
	done <<<"$storages"

	variables=$(api GET "applications/$uuid/envs" |
		jq --argjson replacements "$replacements" --arg environment "$source_environment" "$replace"'
			{data: [.[] | select((.is_preview | not) and .value) | .value as $old
				| {key, value: (if $old == $environment then "preview" else $old | replace end)} | select(.value != $old)]}')
	[[ $(jq '.data | length' <<<"$variables") == 0 ]] || api PATCH "applications/$uuid/envs/bulk" "$variables" >/dev/null

	# This workflow deploys, so Coolify must not deploy on its own, nor stay on a pinned commit.
	# Labels that Coolify does not manage would keep routing the domains of the source.
	settings=$(jq --argjson replacements "$replacements" --arg uuid "$1" --arg branch "$PR_BRANCH" "$replace"'
		.applications[] | select(.uuid == $uuid) | {git_branch: $branch, git_commit_sha: "HEAD", domains: (.fqdn // "" | replace),
			is_auto_deploy_enabled: false, is_preview_deployments_enabled: false, is_container_label_readonly_enabled: true}' <<<"$source")
	api PATCH "applications/$uuid" "$settings" >/dev/null
}

create() {
	local source list environment uuid kind id name dump import password replacements
	local -A dumps=() databases=() volumes=()
	# Clones of other pull requests are in the source environment until they are moved.
	source=$(api GET "$project/$source_environment" |
		jq 'map_values(if type == "array" then map(select(.name | test("(^|-)preview-[0-9]+-") | not)) else . end)')
	check "$source"
	list=$(resources "$source")

	# Fresh backups match the files. Redis starts empty.
	for id in $(jq -r '(.postgresqls + .mysqls + .mariadbs)[].uuid' <<<"$source"); do
		back_up "$id"; dumps[$id]=$dump
	done

	trap rollback EXIT
	environment=$(api POST "$project/environments" "$(jq -n --arg name "$setup" '{name: $name}')" | jq -er .uuid)

	# Old and new text in the variables and domains, e.g. app.stage.example.com becomes app-preview-1.preview.example.com.
	replacements=$(jq --arg suffix "-$preview.$PREVIEW_DOMAIN" '[.applications[].fqdn // empty | split(",")[]
		| capture("://(?<host>[^/:]+)").host | [., split(".")[0] + $suffix]]' <<<"$source")
	# One password for all databases, since the source may use one for several.
	password=$(openssl rand -hex 24)
	echo "::add-mask::$password"
	while read -r kind id name; do
		if [[ $kind == databases ]]; then
			clone_database "$id" "$name"; databases[$id]=$uuid
		else
			clone_application "$id" "$name"
		fi
	done <<<"$list"

	for uuid in "${databases[@]}"; do
		api POST "databases/$uuid/start" >/dev/null
	done
	for uuid in "${databases[@]}"; do
		wait_for "databases/$uuid" .status running:healthy ''
	done
	for id in "${!dumps[@]}"; do
		uuid=${databases[$id]}
		import=$(api POST "databases/$uuid/imports" "$(jq -n --arg path "${dumps[$id]}" '{source: "server", path: $path}')" | jq -er .id)
		wait_for "databases/$uuid/imports/$import" .status finished 'error|killed|cancelled|closed'
	done
	api PATCH "$project/environments/$environment" "$(jq -n --arg name "$preview" '{name: $name}')" >/dev/null
	trap - EXIT
}

deploy() {
	local environment details list application urls deployment deployments=()
	# Coolify rejects other names, but only halfway through the setup.
	[[ ${PR_BRANCH:?} =~ ^[a-zA-Z0-9/_.-]+$ ]] || { echo "Coolify does not support the branch name $PR_BRANCH" >&2; exit 1; }
	environment=$(environment_uuid "$preview")
	if [[ -z $environment ]]; then
		remove
		create
	fi

	details=$(api GET "$project/$preview")
	list=$(jq -r '.applications[].uuid' <<<"$details")
	for application in $list; do
		deployments+=("$(api POST "applications/$application/start" | jq -er .deployment_uuid)")
	done

	# Repeated on every run, so a failed attempt is made up for.
	urls=$(jq -r '.applications[].fqdn // empty | split(",")[] | "- " + sub(":[0-9]+"; "")' <<<"$details")
	gh pr comment "$PR_NUMBER" --edit-last --create-if-none --body "Preview, available once the first deployment finishes:

$urls"

	for deployment in "${deployments[@]}"; do
		wait_for "deployments/$deployment" .status 'finished|skipped' 'failed|cancelled-by-user'
	done
}

case ${1:-} in
	deploy | remove) "$1" ;;
	*) echo "Usage: $0 deploy|remove" >&2; exit 1 ;;
esac
