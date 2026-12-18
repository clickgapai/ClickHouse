#!/usr/bin/env bash
# Tags: no-fasttest
# no-fasttest: Arrow is not available in fasttest builds.

# With case-insensitive column matching, declaring the columns of an Arrow file in another case than the file must cost
# about as much as declaring them as spelled in the file, not one comparison per (declared column, file column) pair.

CURDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shell_config.sh
. "$CURDIR"/../shell_config.sh

# Everything runs in clickhouse-local on files in a directory of this test, so no server, log or shared file is involved.
DIR="${CLICKHOUSE_TMP}/${CLICKHOUSE_TEST_UNIQUE_NAME}"
mkdir -p "${DIR}"
trap 'rm -rf "${DIR:?}"' EXIT

# 2000 `Int32` columns <prefix>0001 .. <prefix>2000. Names of equal length are the ones compared character by character.
columns() { echo "arrayStringConcat(arrayMap(i -> concat('$1', leftPad(toString(i), 4, '0'), ' Int32'), range(1, 2001)), ', ')"; }

# 10 files of one row each.
$CLICKHOUSE_LOCAL -q "
    INSERT INTO FUNCTION file('${DIR}/f_{_partition_id}.arrow', 'Arrow') PARTITION BY C0001
    SELECT * FROM format(CSV, $(columns C),
        arrayStringConcat(arrayMap(k -> arrayStringConcat(arrayMap(i -> if(i = 1, k, i), range(1, 2001)), ','), range(1, 11)), '\n'))
    SETTINGS engine_file_truncate_on_insert = 1"

# The same read of the files with the names spelled as in the files (exact) and lower-cased (folded), alternating.
# The profile events of each read go to a file; the "[ 0 ]" ones are the totals over the threads of the query.
for run in 1 2 3; do
    for arm in exact folded; do
        prefix=C
        [ "$arm" = folded ] && prefix=c
        $CLICKHOUSE_LOCAL --print-profile-events --profile-events-delay-ms=-1 -q "
            SELECT sum(arraySum(array(*))), count() FROM file('${DIR}/*.arrow', 'Arrow', $(columns $prefix))
            SETTINGS max_threads = 1, input_format_arrow_case_insensitive_column_matching = 1" 2> "${DIR}/${arm}_${run}.events"
    done
done
# Whatever else the reads printed, such as an error, is passed on.
grep -hvE '\((increment|gauge)\)$' "${DIR}"/*.events >&2

# Interference only adds CPU time, so the minimum of the runs is the cost of a read. A scan of all fields per name makes the
# folded read 15x (release) to 53x (TSan) as expensive as the exact one; a lookup per name makes it 1x in every build.
$CLICKHOUSE_LOCAL -q "
    SELECT multiIf(
        reads != 6, format('Found the CPU time of {} reads instead of 6', toString(reads)),
        folded < 5 * exact, 'OK',
        format('Reading with lower-cased names took {}x the CPU time of reading with exact names', toString(round(folded / exact, 1))))
    FROM
    (
        SELECT count() AS reads, minIf(cpu, arm = 'exact') AS exact, minIf(cpu, arm = 'folded') AS folded
        FROM
        (
            SELECT extract(_file, '^[a-z]+') AS arm, sum(toUInt64(extract(line, ': ([0-9]+)'))) AS cpu
            FROM file('${DIR}/*.events', LineAsString)
            WHERE line LIKE '%[ 0 ] UserTimeMicroseconds: %' OR line LIKE '%[ 0 ] SystemTimeMicroseconds: %'
            GROUP BY _file
        )
    )"
