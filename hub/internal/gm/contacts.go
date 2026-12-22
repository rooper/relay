package gm

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"relay/hub/internal/store"
)

// Contacts come from the phone's address book (one ListContacts request),
// cached in the store for contactsTTL so opening New Message again and again,
// from several Macs, doesn't keep asking the phone. The bridge caches for
// 5 min; a day is plenty for picking recipients, and any number can still be
// typed directly.
const (
	contactsTTL = 24 * time.Hour
	kvContacts  = "contacts"
)

type Contact struct {
	ID              string `json:"id"` // participant id
	ContactID       string `json:"contact_id"`
	Name            string `json:"name"`
	Number          string `json:"number"`
	FormattedNumber string `json:"formatted_number"`
	AvatarColor     string `json:"avatar_color"`
}

type ContactList struct {
	Contacts  []Contact `json:"contacts"`
	FetchedAt int64     `json:"fetched_at"` // unix ms; 0 = never fetched
	// Error is set when a refresh was due but failed; Contacts is then the
	// older cached list (and FetchedAt says how old).
	Error string `json:"error,omitempty"`
}

func (m *Manager) loadContacts(ctx context.Context) (ContactList, error) {
	var cl ContactList
	raw, err := m.store.GetKV(ctx, kvContacts)
	if errors.Is(err, store.ErrNotFound) {
		return ContactList{Contacts: []Contact{}}, nil
	} else if err != nil {
		return cl, err
	}
	if err := json.Unmarshal(raw, &cl); err != nil {
		return cl, err
	}
	if cl.Contacts == nil {
		cl.Contacts = []Contact{}
	}
	return cl, nil
}

// SaveContacts replaces the cached contact list (also used by the seed tool).
func (m *Manager) SaveContacts(ctx context.Context, contacts []Contact, fetchedAt time.Time) error {
	raw, err := json.Marshal(ContactList{Contacts: contacts, FetchedAt: fetchedAt.UnixMilli()})
	if err != nil {
		return err
	}
	return m.store.SetKV(ctx, kvContacts, raw)
}

// Contacts returns the cached list, refreshing it from the phone first when
// it's older than contactsTTL and the phone is reachable.
func (m *Manager) Contacts(ctx context.Context) (ContactList, error) {
	m.contactsMu.Lock()
	defer m.contactsMu.Unlock()
	cl, err := m.loadContacts(ctx)
	if err != nil {
		return cl, err
	}
	if time.Since(time.UnixMilli(cl.FetchedAt)) < contactsTTL {
		return cl, nil
	}
	c := m.cli()
	st := m.Status()
	if c == nil || !m.connected() || !st.PhoneResponding {
		if cl.FetchedAt == 0 {
			return cl, ErrNotConnected
		}
		cl.Error = "Couldn't refresh contacts: " + ErrNotConnected.Error()
		return cl, nil
	}
	rctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	resp, err := c.ListContacts(rctx, "")
	if err != nil {
		if cl.FetchedAt == 0 {
			return cl, err
		}
		cl.Error = "Couldn't refresh contacts: " + err.Error()
		return cl, nil
	}
	out := make([]Contact, 0, len(resp.GetContacts()))
	for _, ct := range resp.GetContacts() {
		num := ct.GetNumber()
		out = append(out, Contact{
			ID:              ct.GetParticipantID(),
			ContactID:       ct.GetContactID(),
			Name:            ct.GetName(),
			Number:          num.GetNumber(),
			FormattedNumber: num.GetFormattedNumber(),
			AvatarColor:     ct.GetAvatarHexColor(),
		})
	}
	now := time.Now()
	if err := m.SaveContacts(ctx, out, now); err != nil {
		return cl, err
	}
	m.log.Info().Int("count", len(out)).Msg("Fetched contacts from phone")
	return ContactList{Contacts: out, FetchedAt: now.UnixMilli()}, nil
}
