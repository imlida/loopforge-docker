#!/bin/bash
# ---------------------------------------------------------------------------
# MySQL client connected to the platform's database, AGENTFLOW_MYSQL_DSN.
#
#   docker exec -it loopforge loopforge-mysql                 SQL shell
#   docker exec -i  loopforge loopforge-mysql < script.sql    run a script
#   docker exec loopforge loopforge-mysql -N -e 'SELECT ...'  one query
#
# Every argument goes on to the client (MariaDB's, which speaks MySQL 8.4's
# caching_sha2_password). The DSN is the Go driver's format,
# [user[:password]@][net[(addr)]]/dbname[?params], split the way the driver
# splits it: the database after the last '/', the user before the last '@'.
# ---------------------------------------------------------------------------
set -euo pipefail

dsn=${AGENTFLOW_MYSQL_DSN:-}
if [ -z "$dsn" ] || [[ $dsn != */* ]]; then
    echo "loopforge-mysql: AGENTFLOW_MYSQL_DSN is not set or has no /database" >&2
    exit 2
fi

left=${dsn%/*}
right=${dsn##*/}
database=${right%%\?*}

userinfo='' netaddr=$left
if [[ $left == *@* ]]; then
    userinfo=${left%@*}
    netaddr=${left##*@}
fi
user=${userinfo%%:*}
password=''
[[ $userinfo != *:* ]] || password=${userinfo#*:}

net=${netaddr%%(*}
address=''
if [[ $netaddr == *'('*')' ]]; then
    address=${netaddr#*(}
    address=${address%)}
fi

connection=()
case ${net:-tcp} in
    unix)
        connection=(--protocol=SOCKET --socket="${address:-/var/run/mysqld/mysqld.sock}")
        ;;
    tcp | tcp6)
        address=${address:-127.0.0.1:3306}
        if [[ $address == \[*\]* ]]; then # [IPv6]:port
            host=${address%%]*}
            host=${host#[}
            port=${address##*]}
            port=${port#:}
        elif [[ $address == *:* ]]; then
            host=${address%:*}
            port=${address##*:}
        else
            host=$address
            port=''
        fi
        connection=(--protocol=TCP --host="$host" --port="${port:-3306}")
        ;;
    *)
        echo "loopforge-mysql: unsupported network '$net' in AGENTFLOW_MYSQL_DSN" >&2
        exit 2
        ;;
esac

[ -z "$user" ] || connection+=(--user="$user")
[ -z "$database" ] || connection+=(--database="$database")

# The seeds are UTF-8 with Chinese text. Say so, or a client that defaults to
# latin1 stores every character double-encoded.
# The real client by its path: during seeding the mysql shim, which calls this
# script, comes first in PATH.
export MYSQL_PWD=$password
exec /usr/bin/mysql --default-character-set=utf8mb4 "${connection[@]}" "$@"
