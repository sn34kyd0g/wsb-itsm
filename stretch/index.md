<!-- ai-generated: 80% - Claude wrote the text from the output of my ring, the transcripts are cqlsh's and itsmlab's own words as they came, I ran every command and checked the numbers -->
# Stretch 3: a secondary index is a materialized view

I put an index on `actor` of a copy of `events_by_actor` and looked at what the database made of it. The index is a table of its own, partitioned by `actor` alone. It gathers back every bucket of one actor that my key `((actor, day, bucket), created_at, event_id)` spreads out, so the database convicts the index's view, a table I never wrote. The file is `stretch/index.cql`. Everything below ran on my three-node ring (ScyllaDB 2026.4.1) with the practice slice (66,249 events).

## 1. The keyspace of db/schema.cql refuses an index

```
docker compose -f ring/compose.yml exec n1 cqlsh -e "CREATE INDEX IF NOT EXISTS probe_idx ON gh.events_by_actor (actor);"
<stdin>:1:InvalidRequest: Error from server: code=2200 [Invalid query] message="Materialized views and secondary indexes are not supported on the keyspace 'gh': The keyspace 'gh' is required to be RF-rack-valid. That condition is violated for DC 'datacenter1': RF=3 vs. rack count=1."
```

`gh` has tablets and RF 3 (D-03) and the ring has one rack: a tablets keyspace takes views only when the replication factor is 1 or the number of racks. So `stretch/index.cql` creates `gh_vnodes` with `tablets = {'enabled': false}`, puts a copy of `events_by_actor` in it (the same columns, types and key) and the index `actor_idx` on `actor`. `gh` itself is not touched. (Docker's own hint line under the error is left out.)

## 2. system_schema.views, before and after

```
docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, view_name, base_table_name FROM system_schema.views;"

 keyspace_name | view_name | base_table_name
---------------+-----------+-----------------


(0 rows)
```

```
Get-Content 'stretch\index.cql' | docker compose -f ring/compose.yml exec -T n1 cqlsh
docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, view_name, base_table_name FROM system_schema.views;"

 keyspace_name | view_name       | base_table_name
---------------+-----------------+-----------------
     gh_vnodes | actor_idx_index | events_by_actor

(1 rows)
```

One view appeared. I did not create it: the database made it for the index, named after it with `_index` appended, and its base table is the copy of `events_by_actor`.

## 3. What the view is

```
SELECT index_name, kind, options FROM system_schema.indexes WHERE keyspace_name = 'gh_vnodes';

 index_name | kind       | options
------------+------------+---------------------
  actor_idx | COMPOSITES | {'target': 'actor'}

(1 rows)

SELECT column_name, kind, position, type FROM system_schema.columns WHERE keyspace_name = 'gh_vnodes' AND table_name = 'actor_idx_index';

 column_name | kind          | position | type
-------------+---------------+----------+-----------
       actor | partition_key |        0 |      text
      bucket |    clustering |        2 |       int
  created_at |    clustering |        3 | timestamp
         day |    clustering |        1 |      date
    event_id |    clustering |        4 |    bigint
   idx_token |    clustering |        0 |    bigint

(6 rows)
```

The partition key of the view is `actor` and nothing else. The rest of my key follows as clustering columns (`day`, `bucket`, `created_at`, `event_id`), behind `idx_token`, a column the database adds (the token of the base partition). So `day` and `bucket`, which I put into the partition key to cut one actor into small pieces, only order the rows inside a view partition. They no longer divide them.

## 4. What that does to the data: the view is convicted, the table is not

The 66,249 rows came from my own `gh.events_by_actor` with `COPY`, so the copy has the buckets of my model (`event_id mod 32`):

```
66249 rows exported to 1 files in 0.495 seconds.
66249 rows imported from 1 files in 0 day, 0 hour, 0 minute, and 6.467 seconds (0 skipped).
```

Then every node flushed and the large-data tables read (`itsmlab guardrails 7` reads a view together with its table):

```
.\itsmlab.ps1 guardrails 7 --keyspace gh_vnodes
guardrails 7: 3 nodes flushed (gh_vnodes) and read in 3 s; views read with their tables: gh_vnodes.actor_idx_index
n1 (172.28.70.11): 1 record(s)
  gh_vnodes.actor_idx_index        large_partitions  partition 'github-actions[bot]' 10792 rows 436038 bytes
n2 (172.28.70.12): 1 record(s)
  gh_vnodes.actor_idx_index        large_partitions  partition 'github-actions[bot]' 10792 rows 436038 bytes
n3 (172.28.70.13): 1 record(s)
  gh_vnodes.actor_idx_index        large_partitions  partition 'github-actions[bot]' 10792 rows 436038 bytes
convicted:     gh_vnodes.actor_idx_index (a view of events_by_actor)
not convicted: gh_vnodes.events_by_actor
```

```
docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'gh_vnodes' AND table_name = 'actor_idx_index';"

 keyspace_name | table_name      | partition_key       | rows  | partition_size
---------------+-----------------+---------------------+-------+----------------
     gh_vnodes | actor_idx_index | github-actions[bot] | 10792 |         436038

(1 rows)
```

- The base table has no record on any node: none of its partitions reaches the 1,000 rows from which the course's `scylla.yaml` records one. The 10,792 events of `github-actions[bot]` are about 337 per partition there (10,792 / 32).
- The view has one partition of 10,792 rows (436,038 bytes), more than ten times the 1,000. With RF 3 on three nodes every node holds it and every node records it.
- The same rows on the same replicas, the same bucketing in the base table: only the partition key changed. This is the schema of `db/instructor-hot-partition.cql` (one partition per actor), built by the database behind my back.
- And it only grows: `day` is a clustering column of the view, so the partition of one actor keeps all the days of that actor. In the base table `day` bounds a partition, in the view nothing does.

## 5. What I take from it

- No index on a column that carries the skew (`actor`, `repo`): an index on it is a table partitioned by it. The same holds for any column with few distinct values. An index on `bucket` would be 32 view partitions of about 2,070 rows each on the practice slice (66,249 / 32, arithmetic, not measured).
- My model needs no index. The base tables are already keyed by actor and by repository, and what it costs to keep their partitions small is paid by the reader: `bucket IN :buckets` in `db/model.yaml`, 32 partitions per actor query and 4 per repository query.
- A new access path would be a new table with its own bounded key (D-11), not a `CREATE INDEX` on the skewed column.
