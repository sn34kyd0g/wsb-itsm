---
lab7_ai_draft:
  source: ai
  tool: "Claude Opus 5.5 Extra, claude.ai (new incognito chat), 2026-12-16"
  verdict: confirmed
  slice: practice
  slice_sha256: fd55ad9aaebfb382484d237f4bd49165ab0fcc35b466052f3db4cd7bb586c901
  scylla_yaml_sha256: 5806b13274cf2500f400e389d3280996e4797d7a83131a08925d5a6522f92766
  buckets: {events_by_repo: 29, events_by_actor: 3}
  reason: "nothing recorded for any table on n1, n2 and n3 after the flush; events_by_ticket skipped by the loader (ticket key, D-16)"
lab7_stress:
  image: scylladb/cassandra-stress:3.21.1
  command: "write n=60000 cl=QUORUM -schema replication(strategy=NetworkTopologyStrategy,replication_factor=3) -rate threads=32 fixed=2000/s -node 172.28.70.11 -mode native cql3"
  op_rate: 1981
  p99_ms: 1.0
  p999_ms: 8.4
  max_ms: 15.0
---
<!-- ai-generated: 80% - Claude wrote the prose and the arithmetic from the output of my ring, the transcripts are the database's own words as they came, I ran every command and checked the numbers -->

# Lab 7 evidence

## AI draft

I gave the course's prompt (`ai/PROMPT.md`, saved byte for byte, SHA-256 `39d703fb180dd381826356069276c28b75d2d09ce6b799b02631d0e19bcc045d`) to Claude Opus 5.5 Extra as the first message of a new incognito chat on 16 December 2026. Its first answer was CQL only, with no prose around it. I did not regenerate it or reply to it, and saved it unchanged as `db/ai-model-proposal.cql`. The draft creates keyspace `gh` (`NetworkTopologyStrategy`, `datacenter1: 3`, tablets on) and three tables: `events_by_repo` with partition key `(repo, day, hour, bucket)`, clustering columns `(created_at, event_id)` and `-- buckets: 29`; `events_by_actor` with partition key `(actor, day, hour, minute, bucket)`, the same clustering columns and `-- buckets: 3`; and `events_by_ticket` with partition key `ticket_id` and clustering columns `(at, phase)`.

The ring accepted all four statements; its only remark was the RF-rack warning that every RF 3 keyspace gets on this one-rack ring. `itsmlab load 7` read B from the comments, put the practice slice's 66,249 events into each of the two GH tables and skipped `events_by_ticket`, whose key is made of ticket columns (D-16). After the flush of n1, n2 and n3 the database recorded nothing for any table of the draft:

```
PS> .\itsmlab.ps1 load 7 --keyspace-from db/ai-model-proposal.cql
itsmlab: loading the tables of ai-model-proposal.cql at 172.28.70.11:9042, 172.28.70.12:9042, 172.28.70.13:9042 with the practice slice (66249 events); B for a bucket column from comments
gh.events_by_repo: 66249 rows in 10.3 s (repo, day, hour, bucket, created_at, event_id; bucket = event_id mod 29)
gh.events_by_actor: 66249 rows in 10.4 s (actor, day, hour, minute, bucket, created_at, event_id; bucket = event_id mod 3)
gh.events_by_ticket: skipped: gh.events_by_ticket: its key (ticket_id, at, phase) is made of ticket columns; the slice has no tickets (D-16)
next: `itsmlab guardrails 7 --keyspace <keyspace>` flushes every node and shows what the database recorded

PS> .\itsmlab.ps1 guardrails 7 --keyspace gh
guardrails 7: 3 nodes flushed (gh) and read in 4 s
n1 (172.28.70.11): 0 record(s)
n2 (172.28.70.12): 0 record(s)
n3 (172.28.70.13): 0 record(s)
convicted:     none
not convicted: gh.events_by_actor, gh.events_by_repo, gh.events_by_ticket
```

**Verdict: confirmed.** The database recorded no partition, row or cell over a threshold on any of the three nodes.

Would D-05's bounds have changed that? Beside the database's answer I counted the draft's partitions on the practice slice with a script. The largest partition of `events_by_actor` has 434 rows (`github-actions[bot]`, minute 15:11, bucket 0) and the largest of `events_by_repo` 24 rows. Scaling the bot's per-minute profile to D-05's 12,000 events of one actor gives about 453 rows in its largest partition. To convict `events_by_actor` at B = 3 a single minute would have to hold about 3,000 events of one actor, a quarter of the 12,000; the busiest minute of the six busiest actors of the practice slice holds 10 to 18 % of that actor's events. So the draft would very likely also survive a graded slice, but only because of `minute` in its key: the same B = 3 without it puts 3,643 rows into one partition of the bot, on the same slice, and would be convicted. For `events_by_repo`, 1,500 events over 29 buckets are about 52 rows per partition, safe but wasteful: 55,859 of that table's 59,525 partitions on the practice slice hold a single row.

What I kept in my own model: `day` and a hash `bucket` in the partition key, and `(created_at, event_id)` as clustering columns, where `event_id` keeps two events of the same second apart. What I changed: no `hour` and no `minute` in the key. A slice is 15 minutes of one hourly file, so `hour` divides nothing, and D-09's markers cover hours but not minutes, so a query would have to hard-code the minutes and read up to 16 minutes times B partitions. And I size B from D-05's arithmetic (4 and 32, in `## Model`) instead of 29 and 3. The verdict is about what the database records when it writes; it says nothing about what a query pays to read.

## Guardrails

The instructor's hot-partition schema (`db/instructor-hot-partition.cql`, keyspace `instructor`, `events_by_actor` partitioned by `actor` alone) on my own ring, with the practice slice loaded by `itsmlab load 7 --keyspace-from db/instructor-hot-partition.cql` (66,249 rows into each of its two tables). First the large-data table on `n1` before any flush, then a flush of the keyspace on all three nodes, then the same query again:

```
PS> docker compose -f ring/compose.yml exec -T n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'instructor' AND table_name = 'events_by_actor';"

 keyspace_name | table_name | partition_key | rows | partition_size
---------------+------------+---------------+------+----------------


(0 rows)

PS> docker compose -f ring/compose.yml exec -T n1 nodetool flush instructor
PS> docker compose -f ring/compose.yml exec -T n2 nodetool flush instructor
PS> docker compose -f ring/compose.yml exec -T n3 nodetool flush instructor

PS> docker compose -f ring/compose.yml exec -T n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'instructor' AND table_name = 'events_by_actor';"

 keyspace_name | table_name      | partition_key       | rows  | partition_size
---------------+-----------------+---------------------+-------+----------------
    instructor | events_by_actor | github-actions[bot] | 10792 |         714039

(1 rows)
```

The same query on `n2` and on `n3` printed the same row, and `itsmlab guardrails 7 --keyspace instructor` listed it for all three nodes: `n1`, `n2` and `n3` each hold one record, `instructor.events_by_actor`, partition `github-actions[bot]`, 10792 rows, 714039 bytes, and its verdict was `convicted: instructor.events_by_actor`, `not convicted: instructor.events_by_repo`.

Before the flush the answer is `(0 rows)` because the 66,249 rows of each table were still in memory (memtables). ScyllaDB writes a record into `system.large_partitions` only when it writes an SSTable, at a flush or a compaction, because that is the moment it holds a finished partition whose rows and size it can count. The write itself had succeeded; the conviction exists only once the data is on disk. Every node lists the partition because the keyspace has replication factor 3 on three nodes: each node holds a replica of every partition, flushes its own memtables and judges its own SSTables, and the `system.large_*` tables are local to the node that is asked. The row count is exact, not an estimate: 10,792 is the number of events of `github-actions[bot]` in the practice slice, one row per (`created_at`, `event_id`) under the partition key `actor`. The bytes are interesting too: 714,039 is below the 1 MB size threshold of the course's `scylla.yaml` (1,048,576 bytes), so the partition was convicted by its row count against `compaction_rows_count_warning_threshold: 1000`, not by its size. `events_by_repo` is not listed because the largest repository of this slice has 521 events; D-05 allows 1,500, so that table is convicted on a graded slice near the bound, and the second-largest actor (`renovate[bot]`, 853 events) is under 1,000 only by luck of this hour.

## Model

The three queries come first, as they stand in `db/model.yaml` (`bucket IN :buckets` is bound to `[0, ..., B-1]` and written without parentheses):

- `repo_events`: `SELECT event_id FROM gh.events_by_repo WHERE repo = :repo AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts`
- `actor_events`: the same on `gh.events_by_actor`, with `actor = :actor`
- `ticket_events`: `SELECT at, phase FROM gh.events_by_ticket WHERE ticket_id = :ticket_id`

**The keys.** `events_by_repo` is keyed `((repo, day, bucket), created_at, event_id)` and `events_by_actor` `((actor, day, bucket), created_at, event_id)`. Each query names its whole partition key (`repo` or `actor` and `day` by equality, `bucket` by `IN`) and then a range on the first clustering column, `created_at`, so ScyllaDB answers it by reading B partitions, with no `ALLOW FILTERING`. `event_id` is the last clustering column because `created_at` has a resolution of one second and many events share a second; `event_id` is unique per event, so no two events share a row and none overwrites another (D-11). `bucket` is `event_id mod B`, which a reader cannot know before it has found the event, which is why every query asks for every bucket.

**The arithmetic, against D-05's bounds and not the practice slice's numbers.** An actor with n events puts about n/B of them into a bucket, with a spread (one standard deviation) of about sqrt(n/B), because the remainders of the ids are close to uniform: on the practice slice chi-square is 19.8 on 31 degrees of freedom for `mod 32` and 1.0 on 3 for `mod 4`, and 33,097 ids are even against 33,152 odd. For each table I took the smallest B whose average plus six spreads stays within half of the 1,000-row threshold, to leave room for a skew I cannot see in a slice I have not loaded.

| table | partition key | clustering columns | B | rows per partition at D-05's bound | against 1,000 |
|---|---|---|---|---|---|
| `events_by_repo` | `(repo, day, bucket)` | `created_at, event_id` | 4 | 1,500 / 4 = 375 on average, spread 17, the largest of 4 under 430 | 37 spreads below |
| `events_by_actor` | `(actor, day, bucket)` | `created_at, event_id` | 32 | 12,000 / 32 = 375 on average, spread 19, the largest of 32 under 450 | 33 spreads below |
| `events_by_ticket` | `(ticket_id)` | `at, phase` | none | at most 4 | 250 times below |

For the actor, 450 is 3.9 spreads above the average: the chance that any of the 32 buckets passes it is about 1 in 750, and 1,000 is 33 spreads away. B = 31 would already give 503 at six spreads, B = 24 631, B = 16 909; B = 12 puts the average on the threshold itself, so about half of its buckets would be convicted. For the repository, B = 4 gives 476 at six spreads and B = 3 gives 610. The reserve covers one halving: if every id of a slice had the same parity, `mod 32` would use 16 buckets and the 12,000-event actor would put 750 rows into each (spread 27), still 9 spreads under 1,000, and the repository at `mod 4` would put 750 into each of 2 (spread 19), 13 spreads under; B = 16 for the actor would be convicted by the same skew (1,500 rows in each of 8). On the practice slice the same keys give the bot's 10,792 events 294 to 367 rows per bucket (average 337) and the largest repository's 521 events 110 to 140; `guardrails 7` recorded nothing on n1, n2 and n3 after the flush, and `actor_events` written by hand for the bot between 15:00:00 and 15:00:02 returned its 21 rows.

**What the day bucket does and does not do.** Every event of a slice has the same UTC day, so `day` in the key divides nothing inside a slice. What it bounds is growth over time: without it an actor's partition would grow for as long as the actor stays active, with it a new partition starts every UTC day. It does not keep a day's partition small. A table that took all 96 windows of a day would put about 96 x 375 = 36,000 rows into a bucket of a bot-sized actor, so my B is sized for what the lab loads, one 15-minute window; a table kept for longer would need `hour` in the key too (D-09 has the markers `:hour` and `:hours`) and a B chosen for it.

**What a bucket costs a reader.** Every `actor_events` reads 32 partitions and every `repo_events` 4, whoever the actor is. Most actors have a handful of events, so most of those 32 reads find nothing: all readers pay for the few hot actors. More buckets would only raise that bill, and the arithmetic above is what says 32 are enough.

**`events_by_ticket`.** The key is `((ticket_id), at, phase)`: `ticket_events` names the partition key whole and wants every row of it. A ticket has at most four events, one for each phase it has reached (created, acknowledged, resolved, closed), so its partition holds at most four rows, 250 times under 1,000, and a bucket would only add reads. `at` and `phase` are both in the key because a ticket can be acknowledged at the instant it was created: my test ticket, driven with `X-Test-Clock`, has `created` and `acknowledged` both at 20:10:00Z, and `events_by_ticket` answered 4 rows for its 4 events; with `(ticket_id, at)` alone the second event would have overwritten the first.

## CAP

The transcript below comes from one PowerShell script that printed each command (the `PS>` lines) and then ran it, so the output is the console's, in the order it appeared. The query is `actor_events` with the markers replaced: the bot `github-actions[bot]`, 2025-01-15, all 32 buckets, 15:00:00 to 15:00:02 UTC. The `What's next ... Gordon` lines are Docker Desktop's hint after a command that ends with an error; they are not the database's.

```
PS> docker compose -f ring/compose.yml stop n2 n3
[+] stop 2/2
 ✔ Container itsm-lab7-n3-1 Stopped                                                                                 3.4s
 ✔ Container itsm-lab7-n2-1 Stopped                                                                                 3.3s
PS> docker compose -f ring/compose.yml exec -T n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack
UN 172.28.70.11 22.05 MiB 256    ?    66d491e5-c266-4aae-beb7-6ba990f2dec6 rack1
DN 172.28.70.12 22.09 MiB 256    ?    5b9ea032-6f9b-4741-8f2a-a9b8394904ae rack1
DN 172.28.70.13 22.05 MiB 256    ?    a2c9c424-8838-4ba4-bd0e-0b6e98dc65e8 rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless
PS> docker compose -f ring/compose.yml exec -T n1 cqlsh -e "CONSISTENCY ONE; SELECT event_id FROM gh.events_by_actor WHERE actor = 'github-actions[bot]' AND day = '2025-01-15' AND bucket IN (0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31) AND created_at >= '2025-01-15 15:00:00+0000' AND created_at < '2025-01-15 15:00:02+0000';"
Consistency level set to ONE.

 event_id
-------------
 45588038818
 45588039013
 45588038824
 45588038153
 45588039114
 45588038155
 45588038539
 45588038220
 45588038284
 45588038670
 45588038096
 45588038448
 45588038097
 45588038325
 45588038902
 45588038776
 45588038808
 45588039128
 45588039065
 45588038682
 45588038655

(21 rows)
PS> docker compose -f ring/compose.yml exec -T n1 cqlsh -e "CONSISTENCY QUORUM; SELECT event_id FROM gh.events_by_actor WHERE actor = 'github-actions[bot]' AND day = '2025-01-15' AND bucket IN (0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31) AND created_at >= '2025-01-15 15:00:00+0000' AND created_at < '2025-01-15 15:00:02+0000';"
<stdin>:1:NoHostAvailable: ('Unable to complete the operation against any hosts', {<Host: 172.28.70.11:9042 datacenter1>: Unavailable('Error from server: code=1000 [Unavailable exception] message="Cannot achieve consistency level for cl QUORUM. Requires 2, alive 1" info={\'consistency\': \'QUORUM\', \'required_replicas\': 2, \'alive_replicas\': 1}')})
Consistency level set to QUORUM.

What's next:
    Debug this Compose error with Gordon → docker ai "help me fix this compose error"
PS> Get-Date -Format HH:mm:ss
23:54:50
PS> docker compose -f ring/compose.yml exec -T n1 cqlsh --request-timeout=90 -e "CREATE TABLE gh.cap_probe (pk int PRIMARY KEY);"
<stdin>:1:NoHostAvailable: ('Unable to complete the operation against any hosts', {<Host: 172.28.70.11:9042 datacenter1>: <Error from server: code=0000 [Server error] message="group [abedfda0-f98a-11f1-88c5-bdc63bfa7d64] raft operation [read_barrier] timed out, there is no raft quorum, total voters count 3, alive voters count 1, dead voters [5b9ea032-6f9b-4741-8f2a-a9b8394904ae,a2c9c424-8838-4ba4-bd0e-0b6e98dc65e8]">})

What's next:
    Debug this Compose error with Gordon → docker ai "help me fix this compose error"
PS> Get-Date -Format HH:mm:ss
23:55:51
PS> docker compose -f ring/compose.yml start n2 n3
[+] start 3/3
 ✔ Container itsm-lab7-n1-1 Healthy                                                                                 0.5s
 ✔ Container itsm-lab7-n2-1 Started                                                                                 0.1s
 ✔ Container itsm-lab7-n3-1 Started                                                                                 0.3s
PS> docker compose -f ring/compose.yml exec -T n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack
UN 172.28.70.11 22.04 MiB 256    ?    66d491e5-c266-4aae-beb7-6ba990f2dec6 rack1
UN 172.28.70.12 43.80 MiB 256    ?    5b9ea032-6f9b-4741-8f2a-a9b8394904ae rack1
UN 172.28.70.13 45.55 MiB 256    ?    a2c9c424-8838-4ba4-bd0e-0b6e98dc65e8 rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless
```

**Why `ONE` served and `QUORUM` did not.** The keyspace has replication factor 3 on three nodes, so every node holds a replica of every partition. A read at `ONE` needs 1 replica and a read at `QUORUM` needs 3/2 + 1 = 2. With `n2` and `n3` stopped, one replica was alive: `ONE` was answered from `n1`'s own copy, with 21 rows, and `QUORUM` was refused by the coordinator without reading anything, because it knew that only 1 of the 2 replicas it needed was alive (`Requires 2, alive 1`, in the error's own fields `required_replicas: 2, alive_replicas: 1`). The data was not lost: once the nodes were back, the same query at `QUORUM` returned the same 21 rows.

**Why the schema change waited, and what it waited for.** `CREATE TABLE` does not write to a table, it changes the cluster's schema, and ScyllaDB makes such changes through Raft, in group 0, whose three voters are the three nodes. Raft commits a change only when a majority of the voters has it, which is 2 of 3. With one voter alive `n1` could neither commit the change nor learn that it had been committed, so it waited for a quorum to come back, and gave up after the 60 seconds of `group0_raft_op_timeout_in_ms`: the two `Get-Date` lines are 61 seconds apart. It then answered in its own words, `raft operation [read_barrier] timed out, there is no raft quorum, total voters count 3, alive voters count 1`, and named the two dead voters, which are the host ids of `n2` and `n3` in `nodetool status`. I ran it with `--request-timeout=90`, once: cqlsh's own limit is 10 seconds, and it would have given up first with a timeout message of its own, which is the client's word and says nothing about Raft. The table was not created: after the transcript `system_schema.tables` listed the model's three tables and no `cap_probe`.

**The data plane and the control plane of my ring.** Reading and writing rows is the data plane, and there the consistency level is chosen per request. At `ONE` the ring stayed available on one node out of three, at the price of answering from a single copy; at `QUORUM` it chose consistency and refused rather than answer from fewer replicas than a majority. The same ring was therefore available or not, depending on what the request asked. Schema and topology are the control plane, and there is no such choice: Raft needs a majority for every change, so with one node of three the ring could still serve data, but could not change its own shape, and it said so after a minute instead of changing it on one node's word. It takes a majority again, not only a live node, before a table can be created.

## Stress

The command, run with all three nodes up (`n=60000` is 30 times the rate, so the measured part lasts 30 s after the tool's own warm-up of 15,000 writes), and the tool's summary as printed:

```
PS> docker run --rm --network itsm-lab7_ring scylladb/cassandra-stress:3.21.1 write n=60000 cl=QUORUM -schema "replication(strategy=NetworkTopologyStrategy,replication_factor=3)" -rate threads=32 fixed=2000/s -node 172.28.70.11 -mode native cql3

Results:
Op rate                   :    1,981 op/s  [WRITE: 1,981 op/s]
Partition rate            :    1,981 pk/s  [WRITE: 1,981 pk/s]
Row rate                  :    1,981 row/s [WRITE: 1,981 row/s]
Latency mean              :    0.5 ms [WRITE: 0.5 ms]
Latency median            :    0.4 ms [WRITE: 0.4 ms]
Latency 95th percentile   :    0.5 ms [WRITE: 0.5 ms]
Latency 99th percentile   :    1.0 ms [WRITE: 1.0 ms]
Latency 99.9th percentile :    8.4 ms [WRITE: 8.4 ms]
Latency max               :   15.0 ms [WRITE: 15.0 ms]
Total partitions          :     60,000 [WRITE: 60,000]
Total errors              :          0 [WRITE: 0]
Total GC count            : 0
Total GC memory           : 0.000 KiB
Total GC time             :    0.0 seconds
Avg GC time               :    NaN ms
StdDev GC time            :    0.0 ms
Total operation time      : 00:00:30
```

The op rate is 1,981 against the 2,000 asked for, 0.95 % short, inside D-19's 10 %: the shortfall is the first second, in which the tool completed 1,428 writes, and the last 0.3 s.

**Why p99 and the maximum differ.** Of the 60,000 writes, 99 % finished within 1.0 ms (the median is 0.4 ms), the 99.9th percentile is 8.4 ms and the slowest single write took 15.0 ms: the maximum is 15 times the p99. The per-second lines the tool printed show that the tail is not spread over the run, it sits in a few seconds. In the second that ended at 23.0 s the interval's mean rose from 0.4 to 1.2 ms, its 95th percentile to 7.1 ms, its 99th to 10.4 ms and its maximum to 15.0 ms, the maximum of the whole run, while the median of that second stayed at 0.4 ms. A 95th percentile of 7.1 ms means that at least 5 % of that second's 1,996 writes, about 100, took 7.1 ms or more, and a mean that rose by 0.8 ms over 1,996 writes is about 1.6 s of waiting added up. So it was not one unlucky write: it was a short stretch, of the order of 100 ms, in which every write that came due took 7 to 15 ms instead of 0.4 ms. The next second still shows a p99 of 2.0 ms and a maximum of 6.3 ms, and after that the run is back to a p99 of 0.5 to 0.9 ms. Only four of the 31 intervals have a p99 above 1.1 ms (at 2, 13, 23 and 24 s). The slowest writes therefore did not wait for their replicas' disks, since the median write of the same second took 0.4 ms: they waited for the node, or the machine under it, to answer at its normal speed again. Every node here runs one shard (`--smp 1`, `--overprovisioned 1`) inside Docker Desktop's virtual machine, which on a laptop shares its cores with the other two nodes, the load generator and the host, so a descheduled reactor thread, or a flush or a compaction running on that one shard, is enough. I did not measure which of these it was: the tool's JMX connection failed (`Failed to connect over JMX; not collecting these stats`), so its GC counters read zero because they are not collected, not because no collection happened, and I did not read the nodes' metrics during the run. I call it a slow stretch, not a diagnosed cause.

**What `-rate fixed=` measures that the default would not.** With `fixed=2000/s` a write is due every 0.5 ms, and the tool measures each write from the moment it should have started, not from the moment a thread was free. A slow stretch of about 100 ms therefore leaves about 200 writes that came due during it (100 ms x 2,000 per second), each charged the wait since its own due time: that is how about 60 writes, 0.1 % of 60,000, end up at 8.4 ms or more, which is what the 99.9th percentile says. In the tool's default mode (and with `throttle=`) each of the 32 threads sends its next write only after the previous answer, so during a slow stretch nothing new is issued, the writes that would have queued up are never created, and only the few already in flight carry the delay: the stall hides behind a clean p99.9. That is coordinated omission, as in Lecture 3, and it is why the handout requires `fixed=`.

**What `cl=QUORUM` on replication factor 3 asks of the ring.** For every write the coordinator sends the mutation to all three replicas and answers the client when two of them (QUORUM is 3/2 + 1 = 2, rounded down) have acknowledged it; the third finishes in the background. Each write therefore costs three replica writes, and its latency is that of the second-fastest replica, not the slowest, which is part of why p99 stays near 1 ms while a node-wide slow stretch still shows in the tail. It is also what the `## CAP` section breaks: with two nodes down a QUORUM write, like a QUORUM read, is refused with `Requires 2, alive 1`.
