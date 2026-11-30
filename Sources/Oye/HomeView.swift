import SwiftUI
import AppKit
import OyeCore

/// Oye's own panel, behind your face at the end of the row: you, your people, one way to bring
/// someone in, and a short menu. First run asks you to sign in, then what to call you.
struct HomeView: View {
    @ObservedObject var store: Store
    @State private var page = Page.main
    @State private var name = ""
    @State private var code = ""
    /// Which of the two was copied last, for the button to say so.
    @State private var copied: Copied?

    enum Copied { case code, link }

    enum Page { case main, photo, name, invite, join }

    init(store: Store, page: Page = .main) {
        self.store = store
        _page = State(initialValue: page)
    }

    var body: some View {
        PanelShell {
            VStack(alignment: .leading, spacing: 18) {
                if store.needsSignIn {
                    signIn
                } else if store.myName.isEmpty {
                    welcome
                } else if page == .photo {
                    photo
                } else {
                    main
                }
            }
        }
    }

    // MARK: Signed in

    @ViewBuilder private var main: some View {
        HStack(spacing: 14) {
            Button { page = .photo } label: {
                myFace(56)
                    .overlay(alignment: .bottomTrailing) {
                        Icon(kind: .photo, size: 11)
                            .foregroundStyle(Theme.ink)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white))
                            .overlay(Circle().stroke(Theme.line, lineWidth: 1))
                            .offset(x: 2, y: 2)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Change your photo")
            .help("Change your photo")
            VStack(alignment: .leading, spacing: 3) {
                Text(store.myName)
                    .font(Theme.font(18, .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                quiet("Change name") {
                    name = store.myName
                    page = .name
                }
            }
            Spacer(minLength: 8)
            Toggle(isOn: $store.doNotDisturb) {
                Text("Do not disturb")
                    .font(Theme.font(14))
                    .foregroundStyle(Theme.muted)
            }
            .toggleStyle(.switch)
            .tint(Theme.ink)
            .help("Hold to talk won't play out loud on this Mac.")
        }
        if page == .name {
            field("Your name", text: $name) { saveName() }
            pill("Save", filled: true) { saveName() }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            quiet("Cancel") { page = .main }.frame(maxWidth: .infinity)
        } else {
            rule
            people
            sharing
            bringIn
        }
        notice
        rule
        menu
    }

    private var people: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Your people")
                .font(Theme.font(13, .semibold))
                .foregroundStyle(Theme.muted)
            if store.people.isEmpty {
                Text("Nobody yet")
                    .font(Theme.font(16))
                    .foregroundStyle(Theme.muted)
                    .frame(height: 46)
            } else {
                ForEach(store.people) { person in
                    HStack(spacing: 12) {
                        FaceView(person: person, photo: store.photo(for: person), size: 40)
                        Text(person.name)
                            .font(Theme.font(16, .semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Circle()
                            .fill(store.isHere(person) ? Theme.here : Color(red: 0xCF / 255, green: 0xC9 / 255, blue: 0xC0 / 255))
                            .frame(width: 8, height: 8)
                        Text(store.isHere(person) ? "Here" : "Away")
                            .font(Theme.font(14))
                            .foregroundStyle(Theme.muted)
                    }
                    .frame(height: 46)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button("Remove \(person.name)") { store.remove(person.id) }
                    }
                }
            }
        }
    }

    /// Files on their way to a link for anyone, and the links made so far.
    @ViewBuilder private var sharing: some View {
        let going = store.transfers.filter { $0.to == nil }
        if !going.isEmpty || !store.links.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(going) { transfer in
                    Text("Uploading \(transfer.name) · \(Labels.percent(transfer.fraction))")
                        .font(Theme.font(14))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                ForEach(store.links, id: \.self) { link in
                    Text(link)
                        .font(Theme.font(14))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                if !store.links.isEmpty {
                    Text(store.links.count == 1 ? "Link copied" : "Links copied")
                        .font(Theme.font(13))
                        .foregroundStyle(Theme.muted)
                }
            }
        }
    }

    /// Inviting someone, or using an invite you were sent.
    @ViewBuilder private var bringIn: some View {
        VStack(spacing: 8) {
            if page == .invite, let code = store.inviteCode {
                Text(code)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                // The code is for someone who has Oye: they paste it under "I have an invite".
                pill(copied == .code ? "Code copied" : "Copy code", filled: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = .code
                }
                // The link is for someone who doesn't: it opens a page that gets them Oye first.
                pill(copied == .link ? "Link copied" : "Copy link for someone without Oye", filled: false) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Invite.webLink(for: code, from: store.myName), forType: .string)
                    copied = .link
                }
                HStack(spacing: 18) {
                    quiet("New code") {
                        copied = nil
                        store.makeInvite()
                    }
                    quiet("Done") { page = .main }
                }
            } else if page == .join {
                field("Paste the code", text: $code, submit: join)
                pill("Join", filled: true, action: join)
                    .disabled(Invite.code(in: code) == nil)
                quiet("Cancel") { page = .main }
            } else {
                pill("Invite someone", filled: true) {
                    copied = nil
                    if store.inviteCode == nil { store.makeInvite() }
                    page = .invite
                }
                pill("I have an invite", filled: false) { page = .join }
            }
        }
    }

    private func join() {
        guard Invite.code(in: code) != nil else { return }
        store.join(code)
        code = ""
        page = .main
    }

    private func saveName() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.setName(name)
        page = .main
    }

    // MARK: Your photo

    @ViewBuilder private var photo: some View {
        VStack(spacing: 20) {
            myFace(132)
                .overlay(Circle().stroke(Color.white, lineWidth: 4))
                .shadow(color: Theme.ink.opacity(0.12), radius: 20, x: 0, y: 14)
                .padding(.top, 6)
            Text("Your photo")
                .font(Theme.font(18, .semibold))
                .foregroundStyle(Theme.ink)
            VStack(spacing: 10) {
                pill(store.savingPhoto ? "Saving" : "Choose a photo", filled: true) { store.choosePhoto() }
                    .disabled(store.savingPhoto)
                pill("Remove", filled: false) { store.removePhoto() }
                    .disabled(store.me.flatMap { store.photo(for: $0) } == nil)
            }
            notice
            quiet("Done") { page = .main }
        }
        .frame(maxWidth: .infinity)
    }

    private func myFace(_ size: CGFloat) -> some View {
        let me = store.me ?? Person(id: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, name: store.myName, lastSeen: nil)
        return FaceView(person: me, photo: store.photo(for: me), size: size)
    }

    // MARK: First run

    /// Who you are is your Apple Account.
    @ViewBuilder private var signIn: some View {
        Text("Sign in to get started")
            .font(Theme.font(22, .semibold))
            .foregroundStyle(Theme.ink)
            .padding(.top, 6)
        Button {
            store.signInWithApple()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 18, weight: .medium))
                    .offset(y: -1)
                Text(store.signingIn ? "Waiting for Apple" : "Sign in with Apple")
                    .font(Theme.font(16, .semibold))
            }
            .foregroundStyle(Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Capsule().fill(Theme.ink))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(store.signingIn)
        notice
        rule
        menu
    }

    @ViewBuilder private var welcome: some View {
        Text("What should people call you?")
            .font(Theme.font(22, .semibold))
            .foregroundStyle(Theme.ink)
            .padding(.top, 6)
        field("Your name", text: $name) { store.setName(name) }
        pill("Continue", filled: true) { store.setName(name) }
            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        notice
        rule
        menu
    }

    // MARK: The menu at the bottom

    /// Laid out like a Mac menu: one thing per row, what it does on the left, a detail on the right.
    private var menu: some View {
        VStack(spacing: 0) {
            if let check = store.checkForUpdates {
                MenuRow(title: "Check for updates", detail: Updates.version, action: check)
            } else if !Updates.version.isEmpty {
                MenuRow(title: "Oye", detail: Updates.version, action: nil)
            }
            let signedIn = !store.needsSignIn && !Store.isDemo && !Store.testAccounts
            if signedIn, !store.myName.isEmpty {
                MenuRow(title: store.friendIsOpen ? "Close the test friend" : "Open a test friend", detail: "") {
                    if store.friendIsOpen { store.closeTestFriend() } else { store.openTestFriend() }
                }
            }
            // A hairline between what Oye does and leaving it, when there's anything above.
            if store.checkForUpdates != nil || !Updates.version.isEmpty || (signedIn && !store.myName.isEmpty) {
                Rectangle()
                    .fill(Theme.ink.opacity(0.10))
                    .frame(height: 1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
            }
            if signedIn {
                MenuRow(title: "Sign out", detail: "") { store.signOut() }
            }
            MenuRow(title: "Quit Oye", detail: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.horizontal, -12)
        .padding(.bottom, -8)
        .padding(.top, -6)
    }

    // MARK: Pieces

    private var rule: some View {
        Rectangle().fill(Theme.line).frame(height: 1)
    }

    @ViewBuilder private var notice: some View {
        if let notice = store.notice {
            Text(notice)
                .font(Theme.font(14))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(Theme.font(14))
            .foregroundStyle(Theme.muted)
    }

    private func field(_ prompt: String, text: Binding<String>, submit: @escaping () -> Void) -> some View {
        TextField("", text: text, prompt: Text(prompt).foregroundColor(Theme.muted))
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .font(Theme.font(16))
            .foregroundStyle(Theme.ink)
            .onSubmit(submit)
            .padding(.horizontal, 20)
            .frame(height: 52)
            .background(Capsule().fill(Color.white))
            .overlay(Capsule().stroke(Theme.line, lineWidth: 1))
    }

    private func pill(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Theme.font(16, .semibold))
                .foregroundStyle(filled ? Color.white : Theme.ink)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Capsule().fill(filled ? Theme.ink : Color.white))
                .overlay(Capsule().stroke(filled ? Color.clear : Theme.line, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// One row of the menu at the bottom of Oye's panel. It lights up under the pointer, as a menu does.
private struct MenuRow: View {
    let title: String
    let detail: String
    let action: (() -> Void)?
    @State private var over = false

    var body: some View {
        Button { action?() } label: {
            HStack {
                Text(title)
                    .font(Theme.font(15, .medium))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                Text(detail)
                    .font(Theme.font(15))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.ink.opacity(over && action != nil ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .onHover { over = $0 }
    }
}
