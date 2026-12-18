#!/usr/bin/env bash
# Tags: no-fasttest
# no-fasttest: Arrow is not available in fasttest builds.

# With case-insensitive column matching, declaring the columns of an Arrow file in another case than the file must cost
# about as much as declaring them as spelled in the file, not one comparison per (declared column, file column) pair.

CURDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shell_config.sh
. "$CURDIR"/../shell_config.sh

set -e

DIR="${CLICKHOUSE_TEST_UNIQUE_NAME}"
QUERY_ID_PREFIX="${CLICKHOUSE_DATABASE}-04477-${RANDOM}"
trap 'rm -rf "${CLICKHOUSE_USER_FILES_UNIQUE:?}"' EXIT

# 2000 `Int32` columns <prefix>0001 .. <prefix>2000. Names of equal length are the ones compared character by character.
columns() { echo "arrayStringConcat(arrayMap(i -> concat('$1', leftPad(toString(i), 4, '0'), ' Int32'), range(1, 2001)), ', ')"; }

$CLICKHOUSE_CLIENT -q "
    INSERT INTO FUNCTION file('$DIR/f_{_partition_id}.arrow', 'Arrow') PARTITION BY C0001
    SELECT * FROM format(CSV, $(columns C),
        arrayStringConcat(arrayMap(k -> arrayStringConcat(arrayMap(i -> if(i = 1, k, i), range(1, 2001)), ','), range(1, 11)), '\n'))
    SETTINGS engine_file_truncate_on_insert = 1"

# The same read of the 10 files with the names spelled as in the files (exact) and lower-cased (folded), alternating.
for run in 1 2 3; do
    for arm in exact folded; do
        prefix=C
        [ "$arm" = folded ] && prefix=c
        $CLICKHOUSE_CLIENT --query_id "${QUERY_ID_PREFIX}-${arm}-${run}" -q "
            SELECT sum(arraySum(array(*))), count() FROM file('$DIR/*.arrow', 'Arrow', $(columns $prefix))
            SETTINGS max_threads = 1, input_format_arrow_case_insensitive_column_matching = 1"
    done
done

$CLICKHOUSE_CLIENT -q "SYSTEM FLUSH LOGS query_log"

# Interference only adds CPU time, so the minimum of the runs is the cost of a read. A scan of all fields per name makes the
# folded read from 9.5x (release) to over 20x (TSan) as expensive as the exact one; a lookup per name makes it about 1x.
$CLICKHOUSE_CLIENT -q "
    SELECT if(folded < 3 * exact, 'OK', format('The folded read took {}x the CPU time of the exact read', round(folded / exact, 1)))
    FROM
    (
        SELECT minIf(cpu, arm = 'exact') AS exact, minIf(cpu, arm = 'folded') AS folded
        FROM
        (
            SELECT
                extract(query_id, '-(exact|folded)-') AS arm,
                ProfileEvents['UserTimeMicroseconds'] + ProfileEvents['SystemTimeMicroseconds'] AS cpu
            FROM system.query_log
            WHERE event_date >= yesterday() AND current_database = currentDatabase() AND type = 'QueryFinish'
                AND startsWith(query_id, '${QUERY_ID_PREFIX}-')
        )
        HAVING count() = 6
    )"
