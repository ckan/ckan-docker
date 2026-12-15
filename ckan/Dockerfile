# SPDX-FileCopyrightText: 2006-2024 Open Knowledge Foundation and contributors
# SPDX-FileContributor: PNED G.I.E.
# SPDX-FileContributor: Stichting Health-RI
#
# SPDX-License-Identifier: AGPL-3.0-only

FROM ckan/ckan-base:2.11.7

USER root
RUN chown -R ckan:ckan-sys ${APP_DIR}
USER ckan

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_ROOT_USER_ACTION=ignore \
    PIP_SRC=${APP_DIR}/src

# Security pins (certifi, PyJWT and others; see requirements-pins.txt for the CVEs).
# pip turns on hash checking for every package as soon as a constraints file has hashes, so the
# plugin installs below are constrained by the same versions without their hashes
# (requirements-constraints.txt, which CI checks against the pins). The pins are
# installed with their hashes first (--no-deps: only the pins are hashed): pip does not check the
# files of a package that is already installed, so a hashed install after the plugin installs
# would check nothing. A last step checks that no install moved a pin.
COPY --chown=ckan-sys:ckan-sys requirements-pins.txt requirements-constraints.txt ${APP_DIR}/

# ckanext-scheming and ckanext-fluent are pinned to commits, not to a release tag. The scheming commit is the
# merge of PR #459 (CKAN 2.12 support) and the fluent one carries the 2.12 support (PR #62) and its
# text-empty fix (PR #64). They are chosen ahead of the CKAN upgrade: the image still runs CKAN 2.11, so
# nothing at runtime needs them yet. The scheming commit is 50 commits past the 3.1.0 tag; among them is
# nested repeating_subfields in the web form (PR #446), which the generated schemas use.
RUN set -eux; \
    python -m pip install --no-cache-dir --only-binary :all: --require-hashes --no-deps \
        -r "${APP_DIR}/requirements-pins.txt"; \
    python -m pip install --upgrade --no-cache-dir -c "${APP_DIR}/requirements-constraints.txt" pip "setuptools<82,>=44.1.0" wheel; \
    python -m pip install --no-cache-dir -c "${APP_DIR}/requirements-constraints.txt" \
        -e git+https://github.com/GenomicDataInfrastructure/gdi-userportal-ckanext-gdi-userportal.git@v1.15.2#egg=ckanext-gdi-userportal \
        -e git+https://github.com/GenomicDataInfrastructure/gdi-userportal-ckanext-dcat.git@v2.6.1#egg=ckanext-dcat \
        -e git+https://github.com/ckan/ckanext-dataset-series.git@v0.1.1#egg=ckanext-dataset-series \
        -e git+https://github.com/ckan/ckanext-harvest.git@v1.6.2#egg=ckanext-harvest \
        'ckanext-scheming[requirements] @ git+https://github.com/ckan/ckanext-scheming.git@ea79dc58bf1b0019e4336c5d2c2925aa9d7f39ed' \
        -e git+https://github.com/GenomicDataInfrastructure/gdi-userportal-ckanext-fairdatapoint.git@v1.8.0#egg=ckanext-fairdatapoint \
        -e git+https://github.com/ckan/ckanext-fluent.git@eb5581ac952cd1d0d3ceac78b43adb97e7068895#egg=ckanext-fluent; \
    for requirement in \
        ckanext-gdi-userportal \
        ckanext-dcat \
        ckanext-dataset-series \
        ckanext-harvest \
        ckanext-fairdatapoint \
        ckanext-fluent \
    ; do \
        req_file="${APP_DIR}/src/${requirement}/requirements.txt"; \
        if [ -f "${req_file}" ]; then \
            python -m pip install --no-cache-dir -c "${APP_DIR}/requirements-constraints.txt" -r "${req_file}"; \
        fi; \
    done; \
    python -m pip install --no-cache-dir -c "${APP_DIR}/requirements-constraints.txt" \
        pytest-ckan \
        'factory-boy>=2'; \
    python -m pip check

# No plugin install may have moved a pin: every constraint is still the installed version.
RUN set -eux; \
    python -m pip freeze --all | tr 'A-Z' 'a-z' | sort > /tmp/frozen; \
    tr 'A-Z' 'a-z' < "${APP_DIR}/requirements-constraints.txt" | while IFS= read -r pin; do \
        grep -qxF "$pin" /tmp/frozen || { echo "pin moved or missing: $pin"; exit 1; }; \
    done; \
    rm /tmp/frozen; \
    python -m pip check

USER root

# The base image's system-wide certifi is used by anything that runs as root (prerun.py, entrypoint scripts).
RUN set -eux; \
    python -m pip install --no-cache-dir --only-binary :all: --require-hashes --upgrade -r "${APP_DIR}/requirements-pins.txt"; \
    python -m pip check

### Install cron and supervisor for the harvester.
# Upgrade the base image's Debian packages first: ckan-base lags behind Debian security updates.
# Kernel headers are useless in a container and their fixes ship as new packages that upgrade skips, so remove them.
RUN apt-get update && apt-get upgrade -y \
    && apt-get purge -y --auto-remove linux-headers-amd64 \
    && apt-get install -y --no-install-recommends \
    cron \
    supervisor \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /var/log/ckan/std /var/log/supervisor /etc/supervisor/conf.d \
    && chown -R ckan:ckan-sys /var/log/ckan /var/log/supervisor /etc/supervisor/conf.d

# Config cron job for harvesting
COPY config/supervisord.conf /etc/supervisord.d/ckan.conf
COPY config/crontab /etc/cron.d/ckan-cron
# Outside /srv/app and /usr/local: the dev volumes cover those paths, so an updated script would not reach them.
COPY setup/cron_lock.py /opt/gdi/cron_lock.py


COPY --chown=ckan-sys:ckan-sys docker-entrypoint.d/* /docker-entrypoint.d/
COPY --chown=ckan-sys:ckan-sys patches ${APP_DIR}/patches
COPY --chown=ckan-sys:ckan-sys setup/prerun.py ${APP_DIR}
COPY setup/start_ckan_common.sh setup/start_ckan.sh ${APP_DIR}/

USER ckan

RUN for d in $APP_DIR/patches/*; do \
    if [ -d $d ]; then \
    for f in `ls $d/*.patch | sort -g`; do \
    cd $SRC_DIR/`basename "$d"` && echo "$0: Applying patch $f to $SRC_DIR/`basename $d`"; patch -p1 < "$f" ; \
    done ; \
    fi ; \
    done

USER root
