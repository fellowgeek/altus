mod logging;
mod service;
mod tray;

use altus_sync::state::Mode;
use gtk::{gio, glib, prelude::*};
use service::{Command, Sender, View};
use std::{cell::Cell, path::PathBuf, rc::Rc, sync::mpsc, time::Duration};
use tray::Action;

fn main() -> glib::ExitCode {
    let background = std::env::args_os().any(|arg| arg == "--background");
    let app = application();
    // GApplication forwards subsequent activations over the user's session bus.
    // Only the primary instance creates a worker, a tray and a database writer.
    app.connect_activate(move |app| {
        if let Some(window) = app.windows().first() {
            window.present();
            return;
        }
        let runtime = tokio::runtime::Runtime::new().expect("Could not start Linux sync runtime");
        let (commands, view) = service::launch(&runtime);
        let (actions, tray_events) = mpsc::channel();
        runtime.spawn(tray::serve(actions, view.clone()));
        window(app, commands, view, tray_events, background);
        app.connect_shutdown(move |_| {
            let _keep_runtime_alive = &runtime;
        });
    });
    app.run_with_args(&["altus-sync"])
}

fn application() -> gtk::Application {
    // Adwaita initializes the light or dark palette before GTK styles any
    // widgets. Some GTK themes reference its named colors for the entire form.
    adw::Application::builder()
        .application_id("org.altus.Sync")
        .build()
        .upcast()
}

fn group() -> gtk::Box {
    gtk::Box::new(gtk::Orientation::Vertical, 8)
}
fn label(text: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .wrap(true)
        .selectable(true)
        .build()
}
fn field(parent: &gtk::Box, title: &str, widget: &impl IsA<gtk::Widget>) {
    let caption = gtk::Label::builder()
        .label(title)
        .use_underline(true)
        .xalign(0.0)
        .mnemonic_widget(widget)
        .build();
    parent.append(&caption);
    parent.append(widget);
}
fn button(row: &gtk::Box, title: &str, clicked: impl Fn() + 'static) -> gtk::Button {
    let button = gtk::Button::with_label(title);
    button.connect_clicked(move |_| clicked());
    row.append(&button);
    button
}
fn on_command(sender: &Sender, cmd: fn() -> Command) -> impl Fn() + 'static {
    let sender = sender.clone();
    move || sender.send(cmd())
}
fn open_folder(view: &View, status: &gtk::Label) {
    if let Some(pair) = &view.pair {
        let result = pair.root.check().and_then(|_| {
            gio::AppInfo::launch_default_for_uri(
                &gio::File::for_path(&pair.root.path).uri(),
                None::<&gio::AppLaunchContext>,
            )?;
            Ok(())
        });
        if let Err(e) = result {
            status.set_text(&format!("{e:#}"));
        }
    }
}
// The password and TOTP screens share a session in the worker. Widgets
// retain only the currently typed values and clear secrets on submission.
struct SignInForm {
    login: gtk::Box,
    challenge: gtk::Box,
    server: gtk::Entry,
    folder: gtk::Entry,
    chooser: gtk::Button,
    sign_in: gtk::Button,
    verify: gtk::Button,
    code: gtk::Entry,
    reauth: Rc<Cell<bool>>,
    sign_ins: Cell<u64>,
}
impl SignInForm {
    fn new(content: &gtk::Box, window: gtk::ApplicationWindow, sender: Sender) -> Self {
        let login = group();
        content.append(&login);
        let server = gtk::Entry::builder()
            .placeholder_text("https://cloud.example.org")
            .input_purpose(gtk::InputPurpose::Url)
            .build();
        field(&login, "_Server address", &server);
        let username = gtk::Entry::new();
        field(&login, "_Username", &username);
        let password = gtk::PasswordEntry::builder().show_peek_icon(true).build();
        field(&login, "_Password", &password);
        let folder = gtk::Entry::builder()
            .placeholder_text("Choose an empty folder")
            .hexpand(true)
            .build();
        field(&login, "Sync _folder", &folder);
        let chooser = gtk::Button::with_label("Choose Folder…");
        login.append(&chooser);
        chooser.connect_clicked(glib::clone!(
            #[weak]
            window,
            #[weak]
            folder,
            move |_| {
                let dialog = gtk::FileDialog::builder()
                    .title("Choose an empty sync folder")
                    .build();
                dialog.select_folder(Some(&window), None::<&gio::Cancellable>, move |result| {
                    if let Ok(file) = result
                        && let Some(path) = file.path()
                    {
                        folder.set_text(&path.to_string_lossy());
                    }
                });
            }
        ));
        let sign_in = gtk::Button::with_label("Sign In");
        sign_in.add_css_class("suggested-action");
        login.append(&sign_in);
        sign_in.connect_clicked(glib::clone!(
            #[weak]
            server,
            #[weak]
            username,
            #[weak]
            folder,
            #[weak]
            password,
            #[strong]
            sender,
            move |button| {
                button.set_sensitive(false);
                sender.send(Command::Login {
                    address: server.text().into(),
                    root: PathBuf::from(folder.text().as_str()),
                    user: username.text().into(),
                    password: password.text().into(),
                });
                password.set_text("");
            }
        ));
        password.connect_activate(glib::clone!(
            #[weak]
            sign_in,
            move |_| {
                sign_in.emit_clicked();
            }
        ));

        let challenge = group();
        content.append(&challenge);
        let code = gtk::Entry::builder()
            .input_purpose(gtk::InputPurpose::Digits)
            .max_length(12)
            .build();
        field(&challenge, "_Authenticator code", &code);
        let verify = gtk::Button::with_label("Verify Code");
        verify.add_css_class("suggested-action");
        challenge.append(&verify);
        verify.connect_clicked(glib::clone!(
            #[weak]
            code,
            #[strong]
            sender,
            move |button| {
                button.set_sensitive(false);
                sender.send(Command::Code(code.text().into()));
                code.set_text("");
            }
        ));
        code.connect_activate(glib::clone!(
            #[weak]
            verify,
            move |_| verify.emit_clicked()
        ));
        button(
            &challenge,
            "Back to Sign In",
            on_command(&sender, || Command::CancelLogin),
        );

        Self {
            login,
            challenge,
            server,
            folder,
            chooser,
            sign_in,
            verify,
            code,
            reauth: Rc::new(Cell::new(false)),
            sign_ins: Cell::new(0),
        }
    }

    fn refresh(&self, view: &View) {
        let connected = view.pair.is_some();
        if let Some(pair) = &view.pair {
            self.server.set_text(&pair.address);
            self.folder.set_text(&pair.root.path.to_string_lossy());
        }
        if self.sign_ins.replace(view.sign_ins) != view.sign_ins {
            self.reauth.set(false);
        }
        self.login
            .set_visible((!connected || self.reauth.get()) && !view.challenge);
        self.server.set_editable(!connected);
        self.folder.set_editable(!connected);
        self.chooser.set_sensitive(!connected);
        self.sign_in.set_sensitive(!view.busy_auth);
        self.verify.set_sensitive(!view.busy_auth);
        let focus_code = view.challenge && !self.challenge.is_visible();
        self.challenge.set_visible(view.challenge);
        if focus_code {
            self.code.grab_focus();
        }
    }
}

// Updating controls from a worker snapshot must not emit another settings
// command. The short-lived rendering flag suppresses those GTK signals.
struct Preferences {
    section: gtk::Box,
    location: gtk::Label,
    mode: gtk::DropDown,
    help: gtk::Label,
    downloads: gtk::SpinButton,
    autostart: gtk::CheckButton,
    changing: Rc<Cell<bool>>,
}
impl Preferences {
    fn new(content: &gtk::Box, sender: Sender) -> Self {
        let paired = group();
        content.append(&paired);
        let location = label("");
        paired.append(&location);
        let mode = gtk::DropDown::from_strings(&["Two-way", "Receive only"]);
        field(&paired, "Sync _mode", &mode);
        let help = label("");
        help.add_css_class("dim-label");
        paired.append(&help);
        let downloads = gtk::SpinButton::with_range(1.0, 8.0, 1.0);
        field(&paired, "Concurrent _downloads", &downloads);
        let autostart = gtk::CheckButton::with_mnemonic("Launch at _login");
        content.append(&autostart);
        let changing = Rc::new(Cell::new(false));
        mode.connect_selected_notify(glib::clone!(
            #[strong]
            changing,
            #[strong]
            sender,
            move |dropdown| {
                if !changing.get() {
                    sender.send(Command::Mode(if dropdown.selected() == 1 {
                        Mode::Receive
                    } else {
                        Mode::TwoWay
                    }));
                }
            }
        ));
        downloads.connect_value_changed(glib::clone!(
            #[strong]
            changing,
            #[strong]
            sender,
            move |spin| {
                if !changing.get() {
                    sender.send(Command::Downloads(spin.value_as_int() as usize));
                }
            }
        ));
        autostart.connect_toggled(glib::clone!(
            #[strong]
            changing,
            #[strong]
            sender,
            move |check| {
                if !changing.get() {
                    sender.send(Command::Autostart(check.is_active()));
                }
            }
        ));
        Self {
            section: paired,
            location,
            mode,
            help,
            downloads,
            autostart,
            changing,
        }
    }
    fn refresh(&self, view: &View) {
        self.changing.set(true);
        self.section.set_visible(!view.challenge);
        self.location.set_visible(view.pair.is_some());
        if let Some(pair) = &view.pair {
            self.location
                .set_text(&format!("{}\n{}", pair.address, pair.root.path.display()));
        }
        self.mode
            .set_selected(u32::from(view.settings.mode == Mode::Receive));
        self.help.set_text(match view.settings.mode {
            Mode::Receive => {
                "Cloud changes download here. Local edits are saved in Recovered Files."
            }
            Mode::TwoWay => {
                "Changes in this folder, including deletions, sync to everyone using this library."
            }
        });
        self.downloads.set_value(view.settings.downloads as f64);
        self.autostart.set_active(view.autostart);
        self.changing.set(false);
    }
}

fn window(
    app: &gtk::Application,
    sender: Sender,
    mut updates: tokio::sync::watch::Receiver<View>,
    tray_events: mpsc::Receiver<Action>,
    background: bool,
) {
    let window = gtk::ApplicationWindow::builder()
        .application(app)
        .icon_name("org.altus.Sync")
        .title("Altus Sync Settings")
        .default_width(480)
        .default_height(620)
        .hide_on_close(true)
        .build();
    install_settings_background(&window);
    let content = gtk::Box::new(gtk::Orientation::Vertical, 18);
    for setter in [
        gtk::Box::set_margin_top,
        gtk::Box::set_margin_bottom,
        gtk::Box::set_margin_start,
        gtk::Box::set_margin_end,
    ] {
        setter(&content, 24);
    }
    let scroll = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .child(&content)
        .build();
    window.set_child(Some(&scroll));
    let heading = label("Folder sync");
    heading.add_css_class("title-1");
    content.append(&heading);
    let status = label("Opening Altus…");
    status.set_widget_name("sync-status");
    content.append(&status);

    let sign_in = SignInForm::new(&content, window.clone(), sender.clone());
    let preferences = Preferences::new(&content, sender.clone());
    let paired = &preferences.section;
    let operations = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    paired.append(&operations);
    button(
        &operations,
        "Open Sync Folder",
        glib::clone!(
            #[strong]
            updates,
            #[weak]
            status,
            move || open_folder(&updates.borrow(), &status)
        ),
    );
    let sync = button(
        &operations,
        "Sync Now",
        on_command(&sender, || Command::Sync),
    );
    let pause = button(&operations, "Pause", on_command(&sender, || Command::Pause));
    let account = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    paired.append(&account);
    let reauth = sign_in.reauth.clone();
    let login = sign_in.login.clone();
    button(
        &account,
        "Sign In Again",
        glib::clone!(
            #[strong]
            reauth,
            #[weak]
            login,
            move || {
                reauth.set(true);
                login.set_visible(true);
            }
        ),
    );
    button(
        &account,
        "Disconnect",
        glib::clone!(
            #[weak]
            window,
            #[strong]
            sender,
            move || {
                let dialog = gtk::AlertDialog::builder()
                    .message("Disconnect this folder?")
                    .detail("Altus will remove the saved sign-in. Local and cloud files will stay in place.")
                    .buttons(["Cancel", "Disconnect"])
                    .cancel_button(0)
                    .default_button(0)
                    .build();
                dialog.choose(
                    Some(&window),
                    None::<&gio::Cancellable>,
                    glib::clone!(
                        #[strong]
                        sender,
                        move |result| if result == Ok(1) {
                            sender.send(Command::Disconnect);
                        }
                    ),
                );
            }
        ),
    );
    button(
        &content,
        "Quit Altus",
        glib::clone!(
            #[weak]
            app,
            move || app.quit()
        ),
    );
    app.connect_shutdown(glib::clone!(
        #[strong]
        sender,
        move |_| sender.send(Command::Quit)
    ));
    let mut first = true;
    let mut background = background;
    glib::timeout_add_local(
        Duration::from_millis(100),
        glib::clone!(
            #[weak]
            window,
            #[weak]
            app,
            #[upgrade_or]
            glib::ControlFlow::Break,
            move || {
                for action in tray_events.try_iter() {
                    match action {
                        Action::Settings => window.present(),
                        Action::Quit => app.quit(),
                        Action::Open => open_folder(&updates.borrow(), &status),
                        Action::Sync => sender.send(Command::Sync),
                        Action::Pause => sender.send(Command::Pause),
                    }
                }
                if first || updates.has_changed().unwrap_or(false) {
                    let view = updates.borrow_and_update().clone();
                    first = false;
                    status.set_text(&view.message);
                    sign_in.refresh(&view);
                    preferences.refresh(&view);
                    let connected = view.pair.is_some();
                    operations.set_visible(connected);
                    account.set_visible(connected);
                    pause.set_label(if view.settings.paused {
                        "Resume"
                    } else {
                        "Pause"
                    });
                    sync.set_sensitive(!view.settings.paused);
                    if background && !connected && !view.message.starts_with("Opening") {
                        window.present();
                        background = false;
                    }
                }
                glib::ControlFlow::Continue
            }
        ),
    );
    if !background {
        window.present();
    }
}

fn install_settings_background(window: &gtk::ApplicationWindow) {
    // Keep the wallpaper out of the form even when a theme makes windows
    // translucent. Scope the override to this window and keep its theme color.
    window.add_css_class("altus-settings");
    let provider = gtk::CssProvider::new();
    provider.load_from_data("window.altus-settings { background-color: @window_bg_color; }");
    gtk::style_context_add_provider_for_display(
        &gtk::prelude::WidgetExt::display(window),
        &provider,
        gtk::STYLE_PROVIDER_PRIORITY_USER + 1,
    );
}

#[cfg(test)]
mod appearance_tests {
    use super::*;
    use gtk::cairo::{Context, Format, ImageSurface};

    #[test]
    #[ignore = "requires a display and a private session bus"]
    #[allow(deprecated)] // GTK 4.10 exposes the widget background through its Cairo API.
    fn settings_paints_an_opaque_surface_in_both_color_schemes() {
        let app = application();
        app.register(None::<&gio::Cancellable>).unwrap();
        let window = gtk::ApplicationWindow::builder().application(&app).build();
        let theme = gtk::CssProvider::new();
        theme.load_from_data("window.background { background-color: transparent; }");
        gtk::style_context_add_provider_for_display(
            &gtk::prelude::WidgetExt::display(&window),
            &theme,
            gtk::STYLE_PROVIDER_PRIORITY_USER,
        );
        install_settings_background(&window);

        for scheme in [adw::ColorScheme::ForceLight, adw::ColorScheme::ForceDark] {
            adw::StyleManager::default().set_color_scheme(scheme);
            let mut surface = ImageSurface::create(Format::ARgb32, 64, 64).unwrap();
            let context = Context::new(&surface).unwrap();
            gtk::render_background(&window.style_context(), &context, 0.0, 0.0, 64.0, 64.0);
            drop(context);
            // Sample the window interior, away from its rounded corners and shadow.
            let center = 32 * surface.stride() as usize + 32 * 4;
            let pixels = surface.data().unwrap();
            let argb = u32::from_ne_bytes(pixels[center..center + 4].try_into().unwrap());
            assert_eq!(argb >> 24, 255, "{scheme:?} window background");
            let red = (argb >> 16) & 255;
            assert_eq!(red > 127, scheme == adw::ColorScheme::ForceLight);
        }
    }
}
