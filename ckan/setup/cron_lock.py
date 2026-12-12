# SPDX-FileCopyrightText: Stichting Health-RI
#
# SPDX-License-Identifier: AGPL-3.0-only

"""
Run a command on one replica per interval: `cron_lock.py --name NAME --ttl SECONDS -- COMMAND...`.

Every replica has the same crontab, so with more than one replica every cron job runs once per replica
at the same minute. The job that starts a harvest gather must not: two gathers of the same source race.
The replica that sets the Redis key `gdi:cron-lock:NAME` first runs the command; the others print that
they skip it and exit 0. The key expires after `--ttl` seconds and is not deleted when the command ends,
so a replica whose clock is a few seconds late does not run the job again. Choose a ttl shorter than the
interval of the job and longer than the clock difference between replicas.

The Redis is the one of the harvest queues: `ckan.harvest.mq.*`, from the environment in the envvars plugin's
naming (`CKAN__HARVEST__MQ__HOSTNAME`, ...) when it is set there, else from the CKAN ini. The crontab loads the
container's environment, which the start saves to /opt/gdi/cron.env. A Redis that cannot be reached stops the job (exit 1), because
a job that runs unlocked is the race this script prevents, and the harvest queues need that Redis anyway.
With a single replica the lock is always free and the command always runs.
"""

import argparse
import configparser
import os
import socket
import subprocess
import sys

import redis

KEY_PREFIX = "gdi:cron-lock:"


def redis_from_ini(ini_path):
    """A Redis client for the harvest queue Redis named in the ini."""
    parser = configparser.RawConfigParser(strict=False, interpolation=None)
    if not parser.read(ini_path):
        raise RuntimeError("cannot read {}".format(ini_path))
    options = parser["app:main"]

    def setting(key, default=None):
        # The envvars plugin maps ckan.harvest.mq.hostname to CKAN__HARVEST__MQ__HOSTNAME, and the environment wins,
        # also when it sets an empty value (e.g. no password): the ini only fills in a variable that is absent
        name = key.upper().replace(".", "__")
        return os.environ[name] if name in os.environ else options.get(key, default)

    return redis.Redis(
        host=setting("ckan.harvest.mq.hostname", "localhost"),
        port=int(setting("ckan.harvest.mq.port", "6379")),
        db=int(setting("ckan.harvest.mq.redis_db", "0")),
        password=setting("ckan.harvest.mq.password") or None,
        socket_connect_timeout=5,
        socket_timeout=5,
    )


def take_lock(client, name, ttl):
    """Set the key when it is free: True for the one replica that got it."""
    holder = "{}:{}".format(socket.gethostname(), os.getpid())
    return bool(client.set(KEY_PREFIX + name, holder, nx=True, ex=ttl))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--name", required=True, help="the job: the lock is per name")
    parser.add_argument("--ttl", type=int, required=True, help="seconds the lock is held after it was taken")
    parser.add_argument("--ini", default=os.environ.get("CKAN_INI", "/srv/app/ckan.ini"))
    parser.add_argument("command", nargs=argparse.REMAINDER, help="after --")
    args = parser.parse_args(argv)
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("no command given")
    if args.ttl < 1:
        parser.error("--ttl must be at least 1 second")

    try:
        got_it = take_lock(redis_from_ini(args.ini), args.name, args.ttl)
    except (redis.RedisError, RuntimeError, KeyError, ValueError) as error:
        print("[cron-lock] {}: cannot take the lock, not running the job: {}".format(args.name, error))
        return 1
    if not got_it:
        print("[cron-lock] {}: another replica ran it within the last {}s, skipping".format(args.name, args.ttl))
        return 0
    return subprocess.call(command)


if __name__ == "__main__":
    sys.exit(main())
