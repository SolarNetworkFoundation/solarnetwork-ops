-- operations role
CREATE ROLE solarops WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION
  NOBYPASSRLS;

-- operations admin role: what solarops can do, and read the server's activity, replication, settings
-- and WAL archive status (pg_monitor), as the chunk maintenance views do
-- (tsdb-init-hypertables-maintenance.sql)
CREATE ROLE solarops_admin WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION
  NOBYPASSRLS;
GRANT solarops TO solarops_admin;
GRANT pg_monitor TO solarops_admin;

-- base read-only group
CREATE ROLE solar WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;

-- group for write-access to data input
CREATE ROLE solarinput WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solarinput;

-- group for write-access to data input
CREATE ROLE solarjobs WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solarjobs;

-- group for read-access to node data
CREATE ROLE solarquery WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solarquery;

-- group for write-access to user maintenance, data import
CREATE ROLE solaruser WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solaruser;

-- group for bare-minimum authentication/authorization requests (not in solar group)
CREATE ROLE solarauthn WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;

-- group for OSCP
CREATE ROLE solaroscp WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solaroscp;

-- group for DIN
CREATE ROLE solardin WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solardin;

-- group for DNP3
CREATE ROLE solardnp3 WITH
  NOLOGIN
  NOSUPERUSER
  INHERIT
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
GRANT solar TO solardnp3;
