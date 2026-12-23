#!/usr/bin/env bash
# Clones the Coolify stage environment for a pull request, or removes the clone.
set -euo pipefail

: "${COOLIFY_URL:?}" "${COOLIFY_TOKEN:?}" "${COOLIFY_PROJECT_UUID:?}" "${COOLIFY_DESTINATION_UUID:?}" "${PREVIEW_DOMAIN:?}"
[[ ${PR_NUMBER:?} =~ ^[0-9]+$ ]] || { echo "Invalid pull request number" >&2; exit 1; }

preview="pr-$PR_NUMBER"
# Renamed to $preview once complete, so an interrupted setup is never mistaken for a preview.
setup="$preview-setup"
project="projects/$COOLIFY_PROJECT_UUID"
# Idle clone of the stage application that is attached to the files volume of stage.
helper="$preview-files-source"
poll_seconds=${POLL_SECONDS:-10}
created=()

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

# Usage: resource <environment json> <relation> <name>
resource() {
	jq -er --arg relation "$2" --arg name "$3" '.[$relation][] | select(.name == $name) | .uuid' <<<"$1" ||
		{ echo "No resource named $3 in $2" >&2; return 1; }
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
	# Deleting the helper with its volumes would delete the files of stage.
	[[ $3 == "$helper" ]] && volumes=false
	# Docker cleanup is server-wide and would also prune images of other environments.
	echo "$1/$2?delete_volumes=$volumes&docker_cleanup=false"
}

remove() {
	local environment_name environment resources kind uuid name
	for environment_name in "$preview" "$setup"; do
		environment=$(environment_uuid "$environment_name")
		[[ $environment ]] || continue
		resources=$(api GET "$project/$environment" | jq -r '
			(.applications[] | "applications \(.uuid) \(.name)"), ((.postgresqls + .redis)[] | "databases \(.uuid) \(.name)")')
		while read -r kind uuid name; do
			[[ $uuid ]] || continue
			api DELETE "$(deletion "$kind" "$uuid" "$name")" >/dev/null
		done <<<"$resources"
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

# Usage: clone <applications|databases> <source uuid> <name> [copy volumes]; sets $uuid.
# Clones start out in stage, so their names must differ from those of the originals.
clone() {
	uuid=$(api POST "$1/$2/clone" "$(jq -n --arg destination "$COOLIFY_DESTINATION_UUID" --arg name "$3" \
		--argjson volumes "${4:-false}" '{destination_uuid: $destination, name: $name, clone_volumes: $volumes}')" | jq -er .uuid)
	created+=("$(deletion "$1" "$uuid" "$3")")
	# A clone with volumes comes from the helper, which already is in the setup environment.
	[[ ${4:-} ]] && return
	api POST "$1/$uuid/move" "$(jq -n --arg environment "$environment" '{environment_uuid: $environment}')" >/dev/null
}

# Usage: files_volume <application uuid> <field>
files_volume() {
	api GET "applications/$1/storages" |
		jq -er --arg field "$2" '.persistent_storages[] | select(.mount_path == "/app/web/files") | .[$field]'
}

# Usage: mount_files_of <application uuid> <uuid of the application that owns the files>
mount_files_of() {
	local storage volume
	storage=$(files_volume "$1" uuid)
	volume=$(files_volume "$2" name)
	api PATCH "applications/$1/storages" "$(jq -n --arg uuid "$storage" --arg name "$volume" \
		'{type: "persistent", uuid: $uuid, name: $name}')" >/dev/null
}

create() {
	local stage environment uuid stage_postgres stage_redis stage_application stage_queue helper_uuid postgres redis application queue
	local postgres_password redis_password backup backups executions previous dump import variables domains
	stage=$(api GET "$project/stage")
	stage_postgres=$(resource "$stage" postgresqls postgresql)
	stage_redis=$(resource "$stage" redis redis)
	stage_application=$(resource "$stage" applications application)
	stage_queue=$(resource "$stage" applications queue)

	# A fresh backup matches the files.
	backup=$(api GET "databases/$stage_postgres/backups" | jq -er '.[0].uuid')
	executions="databases/$stage_postgres/backups/$backup/executions"
	previous=$(api GET "$executions" | jq -r '.executions | max_by(.created_at) | .uuid')
	api PATCH "databases/$stage_postgres/backups/$backup" '{"backup_now": true}' >/dev/null
	wait_for "$executions" ".executions | max_by(.created_at) | if .uuid == \"$previous\" then \"waiting\" else .status end" success failed
	dump=$(api GET "$executions" | jq -er '.executions | map(select(.status == "success")) | max_by(.created_at) | .filename')

	trap rollback EXIT
	environment=$(api POST "$project/environments" "$(jq -n --arg name "$setup" '{name: $name}')" | jq -er .uuid)

	clone databases "$stage_postgres" "$preview-postgresql"; postgres=$uuid
	clone databases "$stage_redis" "$preview-redis"; redis=$uuid
	# Coolify stops and redeploys a running application to copy its volumes, so an idle helper stands in for stage.
	clone applications "$stage_application" "$helper"; helper_uuid=$uuid
	# A push to main must not start the helper on the files of stage.
	api PATCH "applications/$helper_uuid" '{"is_auto_deploy_enabled": false}' >/dev/null
	mount_files_of "$helper_uuid" "$stage_application"
	clone applications "$helper_uuid" "$preview-application" true; application=$uuid
	api DELETE "$(deletion applications "$helper_uuid" "$helper")" >/dev/null
	clone applications "$stage_queue" "$preview-queue"; queue=$uuid

	# The queue works on the files of the application, but its clone gets a volume of its own.
	mount_files_of "$queue" "$application"

	# The clone inherits the backup schedule of stage.
	backups=$(api GET "databases/$postgres/backups" | jq -r '.[].uuid')
	for backup in $backups; do
		api DELETE "databases/$postgres/backups/$backup" >/dev/null
	done

	postgres_password=$(openssl rand -hex 24)
	redis_password=$(openssl rand -hex 24)
	echo "::add-mask::$postgres_password"
	echo "::add-mask::$redis_password"
	api PATCH "databases/$postgres" "$(jq -n --arg password "$postgres_password" '{postgres_password: $password}')" >/dev/null
	api PATCH "databases/$redis" "$(jq -n --arg password "$redis_password" '{redis_password: $password}')" >/dev/null

	# CRAFT_SECURITY_KEY stays the one of stage, which encrypted the imported data.
	variables=$(jq -n \
		--arg postgres "$postgres" --arg postgres_password "$postgres_password" \
		--arg redis "$redis" --arg redis_password "$redis_password" \
		--arg suffix "$preview.$PREVIEW_DOMAIN" '{
			CRAFT_ENVIRONMENT: "preview",
			CRAFT_DB_SERVER: $postgres,
			CRAFT_DB_PASSWORD: $postgres_password,
			REDIS_HOSTNAME: $redis,
			REDIS_PASSWORD: $redis_password,
			CRAFT_BASE_CP_URL: "https://craft-\($suffix)",
			SITE_ALPHA_URL: "https://craft-alpha-\($suffix)",
			SITE_BETA_URL: "https://craft-beta-\($suffix)",
			SITE_GAMMA_URL: "https://craft-gamma-\($suffix)"
		} | {data: to_entries | map(. + {is_runtime: true, is_buildtime: false})}')
	domains=$(jq -r '[.data[] | select(.key | endswith("_URL")) | .value] | join(",")' <<<"$variables")

	api PATCH "applications/$application/envs/bulk" "$variables" >/dev/null
	api PATCH "applications/$queue/envs/bulk" "$variables" >/dev/null
	# This workflow deploys, so pushes must not deploy a second time through Coolify.
	api PATCH "applications/$application" "$(jq -n --arg branch "$PR_BRANCH" --arg domains "$domains" \
		'{git_branch: $branch, domains: $domains, is_auto_deploy_enabled: false}')" >/dev/null
	api PATCH "applications/$queue" "$(jq -n --arg branch "$PR_BRANCH" \
		'{git_branch: $branch, domains: "", is_auto_deploy_enabled: false}')" >/dev/null

	api POST "databases/$postgres/start" >/dev/null
	api POST "databases/$redis/start" >/dev/null
	wait_for "databases/$postgres" .status running:healthy ''
	wait_for "databases/$redis" .status running:healthy ''

	import=$(api POST "databases/$postgres/imports" "$(jq -n --arg path "$dump" '{source: "server", path: $path}')" | jq -er .id)
	wait_for "databases/$postgres/imports/$import" .status finished 'error|killed|cancelled|closed'
	api PATCH "$project/environments/$environment" "$(jq -n --arg name "$preview" '{name: $name}')" >/dev/null
	trap - EXIT
}

deploy() {
	local environment details name application deployment deployments=()
	# Coolify rejects other names, but only halfway through the setup.
	[[ ${PR_BRANCH:?} =~ ^[a-zA-Z0-9/_.-]+$ ]] || { echo "Coolify does not support the branch name $PR_BRANCH" >&2; exit 1; }
	environment=$(environment_uuid "$preview")
	if [[ -z $environment ]]; then
		remove
		create
	fi

	details=$(api GET "$project/$preview")
	for name in application queue; do
		application=$(resource "$details" applications "$preview-$name")
		deployments+=("$(api POST "applications/$application/start" | jq -er .deployment_uuid)")
	done

	# Repeated on every run, so a failed attempt is made up for.
	gh pr comment "$PR_NUMBER" --edit-last --create-if-none --body "Preview: https://craft-alpha-$preview.$PREVIEW_DOMAIN
Control panel: https://craft-$preview.$PREVIEW_DOMAIN

Available once the first deployment finishes."

	for deployment in "${deployments[@]}"; do
		wait_for "deployments/$deployment" .status 'finished|skipped' 'failed|cancelled-by-user'
	done
}

case ${1:-} in
	deploy | remove) "$1" ;;
	*) echo "Usage: $0 deploy|remove" >&2; exit 1 ;;
esac
