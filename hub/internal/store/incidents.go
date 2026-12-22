package store

import "context"

// Incident is one distinct problem, however often it happened.
type Incident struct {
	Fingerprint string `json:"id"`
	Source      string `json:"source"`
	Kind        string `json:"kind"`
	Detail      string `json:"detail"`
	Version     string `json:"version"`
	Count       int    `json:"count"`
	FirstAt     int64  `json:"first_at"`
	LastAt      int64  `json:"last_at"`
	SentAt      int64  `json:"sent_at"`
	SentVersion string `json:"sent_version"`
	SentCount   int    `json:"-"`
}

// RecordIncident counts an occurrence (creating the incident if it's new).
func (s *Store) RecordIncident(ctx context.Context, i Incident) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO incidents (fingerprint, source, kind, detail, version, count, first_at, last_at)
		VALUES (?, ?, ?, ?, ?, 1, ?, ?)
		ON CONFLICT(fingerprint) DO UPDATE SET count = count + 1, last_at = excluded.last_at,
		version = excluded.version, detail = excluded.detail`,
		i.Fingerprint, i.Source, i.Kind, i.Detail, i.Version, i.LastAt, i.LastAt)
	return err
}

// Incidents returns the latest incidents, newest first.
func (s *Store) Incidents(ctx context.Context) ([]Incident, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT fingerprint, source, kind, detail, version, count, first_at, last_at,
		sent_at, sent_version, sent_count FROM incidents ORDER BY last_at DESC LIMIT 200`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Incident{}
	for rows.Next() {
		var i Incident
		if err := rows.Scan(&i.Fingerprint, &i.Source, &i.Kind, &i.Detail, &i.Version, &i.Count, &i.FirstAt, &i.LastAt,
			&i.SentAt, &i.SentVersion, &i.SentCount); err != nil {
			return nil, err
		}
		out = append(out, i)
	}
	return out, rows.Err()
}

// MarkIncidentSent records that the fixer has it.
func (s *Store) MarkIncidentSent(ctx context.Context, i Incident, at int64) error {
	_, err := s.db.ExecContext(ctx, `UPDATE incidents SET sent_at = ?, sent_version = ?, sent_count = ? WHERE fingerprint = ?`,
		at, i.Version, i.Count, i.Fingerprint)
	return err
}
