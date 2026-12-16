CREATE KEYSPACE gh
WITH replication = {'class': 'NetworkTopologyStrategy', 'datacenter1': 3}
AND tablets = {'enabled': true};
-- buckets: 29
CREATE TABLE gh.events_by_repo (
repo text,
day date,
hour int,
bucket int,
created_at timestamp,
event_id bigint,
PRIMARY KEY ((repo, day, hour, bucket), created_at, event_id)
);
-- buckets: 3
CREATE TABLE gh.events_by_actor (
actor text,
day date,
hour int,
minute int,
bucket int,
created_at timestamp,
event_id bigint,
PRIMARY KEY ((actor, day, hour, minute, bucket), created_at, event_id)
);
CREATE TABLE gh.events_by_ticket (
ticket_id text,
at timestamp,
phase text,
priority text,
state text,
PRIMARY KEY ((ticket_id), at, phase)
);
