package main

import (
	"errors"
	"slices"
	"testing"

	"go.mau.fi/whatsmeow/types"
)

var rahul = types.NewJID("919800000002", types.DefaultUserServer)

// twoPriyasAndRahul has Priya Shah, Rahul Rao and Priya Rao, so "@Priya" alone is unclear.
func twoPriyasAndRahul() members {
	contacts := map[types.JID]types.ContactInfo{
		priya: {FullName: "Priya Shah"}, rahul: {FullName: "Rahul Rao"}, me.Phone: {FullName: "Priya Rao"},
	}
	m := make(members)
	for id := range contacts {
		m.add(types.GroupParticipant{JID: id}, contacts)
	}
	return m
}

func TestGroupMentions(t *testing.T) {
	lid := types.NewJID("45678901234567", types.HiddenUserServer)
	contacts := map[types.JID]types.ContactInfo{priya: {FullName: "Priya Shah"}, lid: {PushName: "Piya"}, rahul: {FullName: "Rahul Rao"}}
	m := make(members)
	m.add(types.GroupParticipant{JID: lid, LID: lid, PhoneNumber: priya}, contacts)
	m.add(types.GroupParticipant{JID: rahul}, contacts)
	msg, err := m.tag("Hey @Priya Shah, @RAHUL!\n@Piya and @+" + priya.User + " 💬")
	if err != nil {
		t.Fatal(err)
	}
	ext := msg.GetExtendedTextMessage()
	if got, want := ext.GetText(), "Hey @"+lid.User+", @"+rahul.User+"!\n@"+lid.User+" and @"+lid.User+" 💬"; got != want {
		t.Errorf("got %q want %q", got, want)
	}
	if got := ext.GetContextInfo().GetMentionedJID(); !slices.Equal(got, []string{lid.String(), rahul.String()}) {
		t.Fatalf("wrong mentions %v", got)
	}
	received, ok := messageFrom(incoming(family, rahul, msg), Self{Phone: priya, LID: lid}, false)
	if !ok || !received.MentionsMe {
		t.Fatal("not recognized as a mention")
	}
}

func TestTagsNextToPunctuation(t *testing.T) {
	m := twoPriyasAndRahul()
	for text, want := range map[string]string{
		`"@Rahul"`:          `"@` + rahul.User + `"`,
		"“@Rahul”":          "“@" + rahul.User + "”",
		"*@Rahul*":          "*@" + rahul.User + "*",
		"_@Rahul_":          "_@" + rahul.User + "_",
		"(@Rahul)":          "(@" + rahul.User + ")",
		"thanks—@Rahul":     "thanks—@" + rahul.User,
		"@Rahul's turn.":    "@" + rahul.User + "'s turn.",
		"@rahul rao, again": "@" + rahul.User + ", again",
		"@" + rahul.User:    "@" + rahul.User,
	} {
		msg, err := m.tag(text)
		if err != nil || msg.GetExtendedTextMessage().GetText() != want {
			t.Errorf("%q: got %q, %v", text, msg.GetExtendedTextMessage().GetText(), err)
		}
		if got := msg.GetExtendedTextMessage().GetContextInfo().GetMentionedJID(); !slices.Equal(got, []string{rahul.String()}) {
			t.Errorf("%q: mentions %v", text, got)
		}
	}
}

func TestUnclearTagsStopTheSend(t *testing.T) {
	m := twoPriyasAndRahul()
	for text, want := range map[string]error{
		"@Priya!":                errMentionAmbiguous,
		"@Priya Shah and @Priya": errMentionAmbiguous,
		"@Priyanka":              errMentionMissing,
		"@Rahulx":                errMentionMissing,
		"@Priya Rao and @Nobody": errMentionMissing,
		"@everyones":             errMentionMissing,
		"@allison":               errMentionMissing,
		"@+91 98000 00002":       errMentionMissing,
		"@919800000099":          errMentionMissing,
	} {
		if msg, err := m.tag(text); !errors.Is(err, want) || msg != nil {
			t.Errorf("%q: got %v, want %v", text, err, want)
		}
	}
}

func TestTagLikeTextStaysPlain(t *testing.T) {
	for _, text := range []string{"Meet @5pm, @Rahul", "Room @2B for @Rahul", "@everyone and @Rahul", "@All, @Rahul too"} {
		msg, err := twoPriyasAndRahul().tag(text)
		if err != nil {
			t.Fatalf("%q: %v", text, err)
		}
		if got := msg.GetExtendedTextMessage().GetContextInfo().GetMentionedJID(); !slices.Equal(got, []string{rahul.String()}) {
			t.Errorf("%q: mentions %v", text, got)
		}
	}
}

func TestOnlyTagsInGroupsAskForMembers(t *testing.T) {
	for _, tc := range []struct {
		chat types.JID
		text string
	}{
		{priya, "hey @Priya"},
		{family, "hello@example.com https://example.com/@Priya a.@b @@Priya"},
		{family, "Meet @ 5"},
		{family, "https://example.com/?q=@Priya https://x.com/#@Priya WWW.x.com/=@Priya"},
		{family, "no tags"},
	} {
		msg, err := (&names{}).outgoing(t.Context(), tc.chat, tc.text)
		if err != nil || msg.GetConversation() != tc.text {
			t.Errorf("%q changed: %v %v", tc.text, msg, err)
		}
	}
}

func TestAddingMembers(t *testing.T) {
	m := make(members)
	m.add(types.GroupParticipant{}, nil)
	if len(m) != 0 {
		t.Fatalf("a member with no id was added: %v", m)
	}
	m.add(types.GroupParticipant{JID: priya}, map[types.JID]types.ContactInfo{priya: {FullName: "  Priya\u00a0  Shah ", PushName: "P"}})
	m.add(types.GroupParticipant{JID: priya}, nil)
	for _, key := range []string{"priya", "priya shah", "p", priya.User, "+" + priya.User} {
		if m[key] != priya {
			t.Errorf("%q: %v", key, m[key])
		}
	}
}

// Case's Swift side shows a question for each of these exact words.
func TestMentionErrorsKeepTheirWords(t *testing.T) {
	for err, words := range map[error]string{
		errMentionMissing: "mention missing", errMentionAmbiguous: "mention ambiguous", errMentionUnavailable: "mention unavailable",
	} {
		if err.Error() != words {
			t.Errorf("%q became %q", words, err.Error())
		}
	}
}

func TestTagsAfterLinksStillCount(t *testing.T) {
	msg, err := twoPriyasAndRahul().tag("see https://x.com/@Priya then @Rahul, Note:@Rahul")
	if err != nil {
		t.Fatal(err)
	}
	if got, want := msg.GetExtendedTextMessage().GetText(), "see https://x.com/@Priya then @"+rahul.User+", Note:@"+rahul.User; got != want {
		t.Errorf("got %q want %q", got, want)
	}
}
