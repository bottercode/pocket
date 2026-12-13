// The WhatsApp helper links Case to WhatsApp as a device, the way WhatsApp on a computer does, using whatsmeow.
// Case starts it with the folder that holds the session, sends commands on stdin and reads events on stdout.
// It never writes message text or codes anywhere but stdout, and it quits when stdin closes.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCompanionReg"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
)

const sessionFile = "session.sqlite"

func main() {
	folder := flag.String("data", "", "the folder that keeps the WhatsApp session")
	verbose := flag.Bool("verbose", false, "also log whatsmeow's warnings and every event's type to stderr, never message text")
	flag.Parse()
	showWarnings = *verbose
	out := &writer{encoder: json.NewEncoder(os.Stdout)}
	if *folder == "" {
		out.send(Event{Event: "error", Reason: "no data folder"})
		os.Exit(2)
	}
	if err := run(*folder, out); err != nil {
		out.send(Event{Event: "error", Reason: err.Error()})
		os.Exit(1)
	}
}

func run(folder string, out *writer) error {
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return fmt.Errorf("couldn't make the data folder: %w", err)
	}
	unlock, err := lock(folder)
	if err != nil {
		return err
	}
	defer unlock()

	store.SetOSInfo("Case", [3]uint32{1, 0, 0})
	store.DeviceProps.PlatformType = waCompanionReg.DeviceProps_DESKTOP.Enum()
	log := errorsOnly{}
	ctx := context.Background()
	path := filepath.Join(folder, sessionFile)
	container, err := sqlstore.New(ctx, "sqlite3", "file:"+path+"?_foreign_keys=on&_busy_timeout=5000", log)
	if err != nil {
		return fmt.Errorf("couldn't open the session: %w", err)
	}
	_ = os.Chmod(path, 0o600)
	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		return fmt.Errorf("couldn't read the session: %w", err)
	}
	client := whatsmeow.NewClient(device, log)
	// A message this device couldn't decrypt is asked for again from the user's phone too, not only from its sender.
	client.AutomaticMessageRerequestFromPhone = true
	helper := &helper{client: client, names: newNames(client), out: out, folder: folder}
	helper.client.AddEventHandler(helper.handle)

	if helper.client.Store.ID == nil {
		out.send(Event{Event: "notLinked"})
	} else if err := helper.client.Connect(); err != nil {
		out.send(Event{Event: "disconnected", Reason: err.Error()})
	}

	lines := bufio.NewScanner(os.Stdin)
	lines.Buffer(make([]byte, 64*1024), 1024*1024)
	for lines.Scan() {
		var command Command
		if err := json.Unmarshal(lines.Bytes(), &command); err != nil {
			out.send(Event{Event: "error", Reason: "unreadable command"})
			continue
		}
		if quit := helper.do(command); quit {
			return nil
		}
	}
	helper.client.Disconnect()
	helper.forgetIfNotLinked()
	return nil
}

type helper struct {
	client *whatsmeow.Client
	names  *names
	out    *writer
	folder string

	mu      sync.Mutex
	linking context.CancelFunc
}

// do runs one command and says whether the helper should quit.
func (h *helper) do(command Command) bool {
	switch command.Cmd {
	case "link":
		h.link()
	case "cancel":
		h.cancelLinking()
	case "logout":
		h.logout()
		return true
	case "send":
		go h.send(command)
	case "contacts":
		go h.out.send(Event{Event: "contacts", ID: command.ID, Contacts: h.names.everyone(context.Background())})
	default:
		h.out.send(Event{Event: "error", Reason: "unknown command " + command.Cmd})
	}
	return false
}

func (h *helper) link() {
	if h.client.Store.ID != nil {
		h.out.send(Event{Event: "connected", Number: phoneNumber(h.client.Store.ID)})
		return
	}
	h.cancelLinking()
	ctx, cancel := context.WithCancel(context.Background())
	h.setLinking(cancel)
	codes, err := h.client.GetQRChannel(ctx)
	if err != nil {
		h.out.send(Event{Event: "linkFailed", Reason: "error"})
		return
	}
	if err := h.client.Connect(); err != nil {
		h.out.send(Event{Event: "linkFailed", Reason: "offline"})
		return
	}
	go func() {
		for item := range codes {
			switch {
			case item.Event == "code":
				h.out.send(Event{Event: "qr", Code: item.Code})
			case item == whatsmeow.QRChannelSuccess:
				return
			case item == whatsmeow.QRChannelTimeout:
				h.out.send(Event{Event: "linkFailed", Reason: "timeout"})
				return
			default:
				h.out.send(Event{Event: "linkFailed", Reason: "error"})
				return
			}
		}
	}()
}

func (h *helper) cancelLinking() {
	cancel := h.setLinking(nil)
	if cancel == nil {
		return
	}
	cancel()
	if h.client.Store.ID == nil {
		h.client.Disconnect()
		h.forgetIfNotLinked()
	}
}

// setLinking swaps the running link attempt's cancel and returns the one before.
func (h *helper) setLinking(cancel context.CancelFunc) context.CancelFunc {
	h.mu.Lock()
	defer h.mu.Unlock()
	before := h.linking
	h.linking = cancel
	return before
}

// logout unlinks Case on the phone too, then forgets the session. If WhatsApp can't be reached, the session is
// still forgotten here, and the phone drops Case from its linked devices on its own after a while.
func (h *helper) logout() {
	h.cancelLinking()
	if h.client.Store.ID != nil && h.client.WaitForConnection(10*time.Second) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		_ = h.client.Logout(ctx)
		cancel()
	}
	h.client.Disconnect()
	h.forget()
	h.out.send(Event{Event: "loggedOut"})
}

func (h *helper) forget() {
	forgetSession(h.folder)
}

// forgetIfNotLinked keeps the rule that a session file exists only while WhatsApp is linked: opening the store makes
// one before the code is even scanned, and Case reconnects at launch whenever it finds one.
func (h *helper) forgetIfNotLinked() {
	if h.client.Store.ID == nil {
		h.forget()
	}
}

func forgetSession(folder string) {
	for _, name := range []string{sessionFile, sessionFile + "-wal", sessionFile + "-shm"} {
		_ = os.Remove(filepath.Join(folder, name))
	}
}

func (h *helper) send(command Command) {
	chat, err := types.ParseJID(command.Chat)
	if err != nil || command.Text == "" {
		h.out.send(Event{Event: "sendFailed", ID: command.ID, Reason: "bad chat or empty text"})
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if chat.Server == types.DefaultUserServer {
		found, err := h.client.IsOnWhatsApp(ctx, []string{"+" + chat.User})
		if err == nil && (len(found) == 0 || !found[0].IsIn) {
			h.out.send(Event{Event: "sendFailed", ID: command.ID, Reason: "not on WhatsApp"})
			return
		}
		if err == nil {
			chat = found[0].JID
		}
	}
	message, err := h.names.outgoing(ctx, chat, command.Text)
	if err != nil {
		h.out.send(Event{Event: "sendFailed", ID: command.ID, Reason: err.Error()})
		return
	}
	if _, err := h.client.SendMessage(ctx, chat, message); err != nil {
		h.out.send(Event{Event: "sendFailed", ID: command.ID, Reason: err.Error()})
		return
	}
	h.out.send(Event{Event: "sent", ID: command.ID})
}

func (h *helper) handle(event any) {
	if showWarnings {
		fmt.Fprintf(os.Stderr, "event %T\n", event)
	}
	switch event := event.(type) {
	case *events.Connected:
		h.setLinking(nil)
		h.out.send(Event{Event: "connected", Number: phoneNumber(h.client.Store.ID)})
		go h.announceName()
		go h.names.loadGroups(context.Background())
	case *events.LoggedOut:
		h.client.Disconnect()
		h.forget()
		h.out.send(Event{Event: "loggedOut"})
		os.Exit(0)
	case *events.StreamReplaced:
		h.out.send(Event{Event: "disconnected", Reason: "replaced"})
	case *events.Disconnected:
		h.out.send(Event{Event: "disconnected"})
	case *events.UndecryptableMessage:
		if showWarnings {
			fmt.Fprintf(os.Stderr, "undecryptable message: group=%v unavailable=%v mode=%s\n", event.Info.IsGroup,
				event.IsUnavailable, event.DecryptFailMode)
		}
	case *events.Message:
		self := Self{LID: h.client.Store.GetLID()}
		if h.client.Store.ID != nil {
			self.Phone = *h.client.Store.ID
		}
		message, ok := messageFrom(event, self, h.isMuted(event.Info.Chat))
		if ok {
			h.usePhoneNumbers(&message)
			h.name(&message, event)
		}
		if showWarnings {
			fmt.Fprintf(os.Stderr, "message: group=%v fromMe=%v kept=%v kind=%q chat=%s sender=%s named=%v\n", event.Info.IsGroup,
				event.Info.IsFromMe, ok, message.Kind, server(message.Chat), server(message.Sender), message.ChatName != "")
		}
		if ok {
			h.out.send(Event{Event: "message", Message: &message})
		}
	case *events.GroupInfo:
		if event.Name != nil {
			h.names.setGroup(event.JID, event.Name.Name)
		}
	case *events.JoinedGroup:
		h.names.setGroup(event.JID, event.Name)
	}
}

// usePhoneNumbers swaps hidden ids the message didn't carry the number for with the number WhatsApp has on record,
// and says which hidden id a private chat came under, so Case can join what it filed under that id before.
func (h *helper) usePhoneNumbers(message *Message) {
	ctx := context.Background()
	if jid, err := types.ParseJID(message.Chat); err == nil && jid.Server == types.HiddenUserServer {
		if phone := h.names.phoneFor(ctx, jid); phone.Server == types.DefaultUserServer {
			message.Chat = phone.String()
			message.ChatLID = jid.String()
		}
	}
	if jid, err := types.ParseJID(message.Sender); err == nil && jid.Server == types.HiddenUserServer {
		message.Sender = h.names.phoneFor(ctx, jid).String()
	}
}

func server(address string) string {
	if at := strings.LastIndex(address, "@"); at >= 0 {
		return address[at+1:]
	}
	return "?"
}

// name fills in who sent it and what the chat is called, as the user's phone shows them.
func (h *helper) name(message *Message, event *events.Message) {
	ctx := context.Background()
	info := event.Info
	if !info.IsFromMe {
		message.SenderName = h.names.person(ctx, info.Sender, info.PushName)
	}
	if info.IsGroup {
		message.ChatName = h.names.group(ctx, info.Chat)
	} else if info.IsFromMe {
		message.ChatName = h.names.person(ctx, info.Chat, "")
	} else {
		message.ChatName = message.SenderName
	}
}

// announceName tells WhatsApp the device's name, as whatsmeow asks once per connection. It says "unavailable" so the
// phone keeps getting its notifications, which "available" would quiet.
func (h *helper) announceName() {
	if h.client.Store.PushName == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = h.client.SendPresence(ctx, types.PresenceUnavailable)
}

func (h *helper) isMuted(chat types.JID) bool {
	settings, err := h.client.Store.ChatSettings.GetChatSettings(context.Background(), chat)
	return err == nil && settings.MutedUntil.After(time.Now())
}

// writer keeps events whole when several goroutines send at once.
type writer struct {
	mu      sync.Mutex
	encoder *json.Encoder
}

func (w *writer) send(event Event) {
	w.mu.Lock()
	defer w.mu.Unlock()
	_ = w.encoder.Encode(event)
}

// lock makes sure only one helper uses the session at a time.
func lock(folder string) (func(), error) {
	file, err := os.OpenFile(filepath.Join(folder, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("couldn't open the lock: %w", err)
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		file.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, errors.New("already running")
		}
		return nil, fmt.Errorf("couldn't take the lock: %w", err)
	}
	return func() { file.Close() }, nil
}

// showWarnings is set by --verbose, for looking into a problem by hand: whatsmeow's warnings and the kind of each
// event go to stderr, never what a message says. Case never passes it.
var showWarnings bool

// errorsOnly logs whatsmeow's errors to stderr (which Case throws away), and its warnings only with --verbose.
type errorsOnly struct{}

func (errorsOnly) Errorf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "whatsapp: "+format+"\n", args...)
}

func (errorsOnly) Warnf(format string, args ...any) {
	if showWarnings {
		fmt.Fprintf(os.Stderr, "whatsapp warning: "+format+"\n", args...)
	}
}

func (errorsOnly) Infof(string, ...any)        {}
func (errorsOnly) Debugf(string, ...any)       {}
func (log errorsOnly) Sub(string) waLog.Logger { return log }
