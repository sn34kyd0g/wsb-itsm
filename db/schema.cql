-- ai-generated: 70% - Claude drafted the keys, the bucket arithmetic and this CQL from measurements of the practice slice, I reviewed it and ran it on my ring
-- Lab 7 model (DATA-SPEC.md D-03, D-06, D-07). Query first: each partition key below is what its query names in full.
--   events_by_repo:   repo_events,   one repository, a window of at most 15 minutes inside one UTC day
--   events_by_actor:  actor_events,  one actor, the same window
--   events_by_ticket: ticket_events, every event of one ticket (Lab 2 stream, at most four events)
-- bucket = event_id mod B. B is sized from the bounds of D-05, argued in EVIDENCE.md under Model, and repeated in db/model.yaml:
--   events_by_actor B = 32 (12,000 events of one actor: 375 rows per bucket on average, spread about 19)
--   events_by_repo  B = 4  (1,500 events of one repository: 375 rows per bucket on average, spread about 17)
-- event_id is the last clustering column, so two events of the same second never share a row (D-11).

CREATE KEYSPACE gh
  WITH replication = {'class': 'NetworkTopologyStrategy', 'datacenter1': 3}
  AND tablets = {'enabled': true};

CREATE TABLE gh.events_by_repo (
  repo text,
  day date,
  bucket int,
  created_at timestamp,
  event_id bigint,
  PRIMARY KEY ((repo, day, bucket), created_at, event_id)
);

CREATE TABLE gh.events_by_actor (
  actor text,
  day date,
  bucket int,
  created_at timestamp,
  event_id bigint,
  PRIMARY KEY ((actor, day, bucket), created_at, event_id)
);

CREATE TABLE gh.events_by_ticket (
  ticket_id text,
  at timestamp,
  phase text,
  priority text,
  state text,
  PRIMARY KEY ((ticket_id), at, phase)
);
