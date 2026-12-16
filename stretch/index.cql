-- ai-generated: 70% - Claude adapted the course skeleton (the copy of events_by_actor, the index on actor, the comments), I ran it on my ring and read what it did
-- Stretch 3 (D-23): a secondary index is a materialized view. The keyspace gh of db/schema.cql (tablets, RF 3) refuses
-- an index on the one-rack ring because it is not RF-rack-valid, so the index goes on a copy of events_by_actor in a
-- keyspace with tablets disabled. IF NOT EXISTS everywhere, applying the file twice is harmless.
-- The index is on actor, the first column of the partition key: its view is partitioned by actor alone and gathers back
-- the buckets that the base table spreads. What that does is in stretch/index.md.

CREATE KEYSPACE IF NOT EXISTS gh_vnodes
  WITH replication = {'class': 'NetworkTopologyStrategy', 'replication_factor': 3}
  AND tablets = {'enabled': false};

-- the same columns and the same key as gh.events_by_actor of db/schema.cql
-- buckets: 32
CREATE TABLE IF NOT EXISTS gh_vnodes.events_by_actor (
  actor text,
  day date,
  bucket int,
  created_at timestamp,
  event_id bigint,
  PRIMARY KEY ((actor, day, bucket), created_at, event_id)
);

-- the index has a name of mine, so its view is called actor_idx_index
CREATE INDEX IF NOT EXISTS actor_idx ON gh_vnodes.events_by_actor (actor);
