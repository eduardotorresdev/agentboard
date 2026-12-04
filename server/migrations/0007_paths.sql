-- What each transport needs to reach the host, by transport id (docs/transports.md): a JSON object of objects.
ALTER TABLE hosts ADD COLUMN paths TEXT NOT NULL DEFAULT '{}';
