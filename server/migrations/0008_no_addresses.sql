-- Boards reach hosts only over transports that register `paths` (docs/transports.md).
ALTER TABLE hosts DROP COLUMN addresses;
