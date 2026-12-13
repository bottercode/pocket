package main

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"
)

// Case's Swift side matches these reasons word for word.
var (
	errMentionMissing     = errors.New("mention missing")
	errMentionAmbiguous   = errors.New("mention ambiguous")
	errMentionUnavailable = errors.New("mention unavailable")
)

// A tag is an @ not glued to a word, so email addresses and links stay as they are.
var (
	tagStart  = regexp.MustCompile(`(?:^|[^\pL\pN\pM./@])@(\+?[\pL\pN])`)
	phoneLike = regexp.MustCompile(`^(?:\+|\d{7})`)
	everyone  = regexp.MustCompile(`(?i)^(?:everyone|all)\b`)
)

// outgoing builds the message for a chat, turning tags in a group into real mentions.
func (n *names) outgoing(ctx context.Context, chat types.JID, text string) (*waE2E.Message, error) {
	if chat.Server != types.GroupServer || len(tags(text)) == 0 {
		return &waE2E.Message{Conversation: proto.String(text)}, nil
	}
	group, err := n.client.GetGroupInfo(ctx, chat)
	if err != nil {
		return nil, errMentionUnavailable
	}
	contacts, err := n.client.Store.Contacts.GetAllContacts(ctx)
	if err != nil {
		return nil, errMentionUnavailable
	}
	m := make(members)
	for _, p := range group.Participants {
		if p.PhoneNumber.IsEmpty() {
			p.PhoneNumber = n.phoneFor(ctx, p.JID)
		}
		m.add(p, contacts)
	}
	return m.tag(text)
}

// members maps each lowercased name or number to the member it tags. An empty JID means more than one member uses it.
type members map[string]types.JID

func (m members) add(p types.GroupParticipant, contacts map[types.JID]types.ContactInfo) {
	jid := p.JID.ToNonAD()
	if jid.User == "" {
		return
	}
	alias := func(name string) {
		key := strings.ToLower(strings.Join(strings.Fields(name), " "))
		if key == "" {
			return
		}
		if prev, ok := m[key]; ok && prev != jid {
			m[key] = types.EmptyJID
		} else {
			m[key] = jid
		}
	}
	alias(jid.User)
	for _, id := range []types.JID{jid, p.PhoneNumber.ToNonAD(), p.LID.ToNonAD()} {
		if id.User == "" {
			continue
		}
		if id.Server == types.DefaultUserServer {
			alias(id.User)
			alias("+" + id.User)
		}
		c := contacts[id]
		for _, name := range []string{c.FullName, c.FirstName, c.PushName, c.BusinessName} {
			alias(name)
			if words := strings.Fields(name); len(words) > 1 {
				alias(words[0])
			}
		}
	}
}

// tag swaps each @Name for the member's id and lists them as mentions. A tag that names no one or several stops the
// send, except "@everyone", "@all" and ones like "@5pm" that only start with a digit, which stay as written.
func (m members) tag(text string) (*waE2E.Message, error) {
	var body strings.Builder
	var mentions []string
	seen := map[types.JID]bool{}
	cursor := 0
	for _, start := range tags(text) {
		if start < cursor {
			continue
		}
		end, jid, found := m.longest(text, start)
		first, _ := utf8.DecodeRuneInString(text[start:])
		switch {
		case !found && (everyone.MatchString(text[start:]) || unicode.IsDigit(first) && !phoneLike.MatchString(text[start:])):
			continue
		case !found:
			return nil, errMentionMissing
		case jid.IsEmpty():
			return nil, errMentionAmbiguous
		}
		body.WriteString(text[cursor:start])
		body.WriteString(jid.User)
		cursor = end
		if !seen[jid] {
			seen[jid] = true
			mentions = append(mentions, jid.String())
		}
	}
	body.WriteString(text[cursor:])
	return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
		Text: proto.String(body.String()), ContextInfo: &waE2E.ContextInfo{MentionedJID: mentions},
	}}, nil
}

// tags gives where each tag's name starts, leaving out any @ inside a link.
func tags(text string) []int {
	var starts []int
	for _, match := range tagStart.FindAllStringSubmatchIndex(text, -1) {
		if !inLink(text[:match[2]]) {
			starts = append(starts, match[2])
		}
	}
	return starts
}

// inLink tells whether the word that text ends in is a link, as in "example.com/?q=@".
func inLink(text string) bool {
	if i := strings.LastIndexFunc(text, unicode.IsSpace); i >= 0 {
		_, size := utf8.DecodeRuneInString(text[i:])
		text = text[i+size:]
	}
	text = strings.ToLower(text)
	return strings.Contains(text, "://") || strings.HasPrefix(text, "www.")
}

// longest finds the longest whole name at start, so "@Priya Shah" wins over "@Priya".
func (m members) longest(text string, start int) (end int, jid types.JID, found bool) {
	end = start
	for name, id := range m {
		stop := start + len(name)
		if stop <= end || stop > len(text) || !strings.EqualFold(text[start:stop], name) {
			continue
		}
		if next, _ := utf8.DecodeRuneInString(text[stop:]); unicode.IsLetter(next) || unicode.IsNumber(next) || unicode.IsMark(next) {
			continue
		}
		end, jid, found = stop, id, true
	}
	return end, jid, found
}
