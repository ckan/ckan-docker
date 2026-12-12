# shellcheck shell=bash

# SPDX-FileCopyrightText: 2006-2024 Open Knowledge Foundation and contributors
#
# SPDX-License-Identifier: AGPL-3.0-only

# The steps of the container start that the production script (start_ckan.sh) and the development
# script (start_ckan_development.sh) share. Each script sources this file and calls the steps in its
# own order, then starts the web server its own way. A step that must stop the start exits the script.

# Write options to the ini (arguments as for `ckan config-tool`, without the file). A write that
# fails would leave CKAN on a stale or empty setting, so it stops the start.
config_set() {
    if ! ckan config-tool "$CKAN_INI" "$@"
    then
        echo "[start] could not write the CKAN ini...not starting CKAN."
        exit 1
    fi
}

# Generate the secret keys while the ini still has the empty SECRET_KEY placeholder.
set_secret_keys() {
    if grep -qE "SECRET_KEY ?= ?$" "$CKAN_INI"
    then
        local jwt_secret
        echo "Setting SECRET_KEY in ini file"
        config_set "SECRET_KEY=$(python3 -c 'import secrets; print(secrets.token_urlsafe())')"
        config_set "WTF_CSRF_SECRET_KEY=$(python3 -c 'import secrets; print(secrets.token_urlsafe())')"
        jwt_secret=$(python3 -c 'import secrets; print("string:" + secrets.token_urlsafe())')
        config_set "api_token.jwt.encode.secret=${jwt_secret}"
        config_set "api_token.jwt.decode.secret=${jwt_secret}"
    fi
}

# Keys of the extensions that come from the environment. Written on every start, so the ini follows
# the environment after a restart.
set_extension_keys() {
    config_set "ckan.harvest.s3_rdf.aws_access_key=${CKAN_HARVEST_S3_RDF_AWS_ACCESS_KEY}"
    config_set "ckan.harvest.s3_rdf.aws_secret_key=${CKAN_HARVEST_S3_RDF_AWS_SECRET_KEY}"

    if [[ -n "${CKANEXT_FAIRDATAPOINT_BIOPORTAL_API_KEY:-}" ]]
    then
        echo "Adding bioportal_api_key to ini file."
        config_set "ckanext.fairdatapoint.bioportal_api_key=${CKANEXT_FAIRDATAPOINT_BIOPORTAL_API_KEY}"
    fi
}

# cron starts its jobs with an empty environment, and this deployment configures CKAN through it (the
# envvars plugin). Save it for the crontab (/etc/cron.d/ckan-cron), readable by root only: it holds secrets.
save_cron_environment() {
    (umask 077 && python3 -c '
import os, re, shlex
for key in sorted(os.environ):
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key):
        print("export {}={}".format(key, shlex.quote(os.environ[key])))
' > /opt/gdi/cron.env.tmp && mv /opt/gdi/cron.env.tmp /opt/gdi/cron.env) || {
        echo "[cron] could not save the environment for the cron jobs...not starting CKAN."
        exit 1
    }
}

# Generate the dataset schema for the enabled metadata profiles (GDI_METADATA_PROFILES,
# GDI_METADATA_MAIN_PROFILE) and point CKAN at it. This must run before prerun.py: prerun loads
# CKAN, and with it the schema that scheming is configured with.
generate_metadata_profile_schema() {
    local config options
    echo "[metadata-profiles] Generating the dataset schema"
    if ! config=$(PYTHONUSERBASE="${APP_DIR}/.local" python3 -m ckanext.gdi_userportal.profile_packs.generator --output-dir "${APP_DIR}/generated")
    then
        echo "[metadata-profiles] failed...not starting CKAN."
        exit 1
    fi
    if [[ -z "${config//[[:space:]]/}" ]]
    then
        echo "[metadata-profiles] the generator wrote no CKAN options...not starting CKAN."
        exit 1
    fi
    mapfile -t options <<< "$config"
    config_set -s app:main "${options[@]}"
}

# Sync the Solr core with the enabled profiles (see profile_packs/README.md, "Solr schema"): the core
# is created once from the Solr image, so a new profile field would otherwise not reach it. It reads
# every schema of scheming.dataset_schemas (CKAN_INI) and only adds: it never deletes a field (that is
# `solr_schema sync --remove-leftovers`, run by an operator). A failure that only degrades search is
# logged and CKAN starts with the schema the core has; one that would break indexing (exit 3) stops
# the start, because every dataset write would then fail.
sync_solr_schema() {
    local status=0
    echo "[solr-schema] Syncing the Solr schema"
    PYTHONUSERBASE="${APP_DIR}/.local" python3 -m ckanext.gdi_userportal.profile_packs.solr_schema sync \
        --ckan-ini "$CKAN_INI" || status=$?
    case "$status" in
        0) ;;
        3)
            echo "[solr-schema] ERROR: indexing would break with the Solr core as it is (exit 3, see above)...not starting CKAN."
            exit 1
            ;;
        2)
            echo "[solr-schema] WARNING: a schema change was refused (exit 2, see above). Indexing and search keep working with the core as it is; fields of the enabled profiles can be missing from it until the sequence printed above has been run."
            ;;
        *)
            echo "[solr-schema] WARNING: the Solr core could not be read or changed (exit ${status}, see above). CKAN starts with the schema the core has; fields of the enabled profiles can be missing until a start syncs it, then run 'ckan search-index rebuild'."
            ;;
    esac
}

# Run the prerun script to init CKAN and create the default admin user.
# It runs as root, so point it at the ckan user's site-packages, where the image installs the extensions.
run_prerun() {
    if ! PYTHONUSERBASE="${APP_DIR}/.local" python3 prerun.py
    then
        echo "[prerun] failed...not starting CKAN."
        exit 1
    fi
}

# Run any startup scripts provided by images extending this one. The names given as arguments
# (file names, not paths) are skipped: a script that this start already ran.
run_entrypoint_scripts() {
    local f skipped
    if [[ -d "/docker-entrypoint.d" ]]
    then
        for f in /docker-entrypoint.d/*; do
            for skipped in "$@"; do
                if [[ "$(basename "$f")" == "$skipped" ]]
                then
                    echo "$0: Skipping $f (already ran earlier)"
                    continue 2
                fi
            done
            # A script that fails does not stop the start (an `exit` in a .sh file does, and so does a
            # failed config_set), but it is logged with its status: a failed script can leave a
            # setting at its permissive default. Write ini options with config_set so that a
            # failed write is not one of those.
            case "$f" in
                *.sh)     echo "$0: Running init file $f"; . "$f" || echo "[entrypoint] WARNING: $f exited with status $?" ;;
                *.py)     echo "$0: Running init file $f"; python3 "$f" || echo "[entrypoint] WARNING: $f exited with status $?"; echo ;;
                *)        echo "$0: Ignoring $f (not an sh or py file)" ;;
            esac
        done
    fi
}
