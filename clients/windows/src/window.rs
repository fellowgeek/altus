use crate::{
    platform::wide,
    service::{self, Command, View},
};
use altus_sync::state::Mode;
use anyhow::{Result, ensure};
use std::{
    cell::{Cell, RefCell},
    ffi::OsString,
    io,
    mem::{size_of, zeroed},
    os::windows::ffi::OsStringExt,
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};
use tokio::sync::watch;
use windows::{
    Win32::{
        Foundation::HWND as ComWindow,
        System::Com::{
            CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
            CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize,
        },
        UI::Shell::{
            FOS_FORCEFILESYSTEM, FOS_PATHMUSTEXIST, FOS_PICKFOLDERS, FileOpenDialog, IFileDialog,
            SIGDN_FILESYSPATH,
        },
    },
    core::HRESULT,
};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, POINT, RECT, WPARAM},
    Graphics::Gdi::{
        CreateFontW, DeleteObject, GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO,
        MonitorFromWindow,
    },
    System::LibraryLoader::GetModuleHandleW,
    UI::{
        Controls::{
            BST_CHECKED, BST_UNCHECKED, CheckDlgButton, EM_LIMITTEXT, EM_SCROLLCARET,
            EM_SETCUEBANNER, EM_SETREADONLY, EM_SETSEL, IsDlgButtonChecked,
        },
        Input::KeyboardAndMouse::{EnableWindow, SetFocus},
        Shell::{
            NIF_ICON, NIF_MESSAGE, NIF_SHOWTIP, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY,
            NIM_SETFOCUS, NIM_SETVERSION, NIN_SELECT, NOTIFYICON_VERSION_4, NOTIFYICONDATAW,
            Shell_NotifyIconW,
        },
        WindowsAndMessaging::*,
    },
};

const RESOURCE: u16 = 101;
const TITLE: i32 = 1000;
const SERVER: i32 = 1011;
const USER: i32 = 1021;
const PASSWORD: i32 = 1031;
const FOLDER: i32 = 1041;
const BROWSE: i32 = 1042;
const MODE: i32 = 1051;
const AUTOSTART: i32 = 1052;
const MODE_HELP: i32 = 1053;
const CODE: i32 = 1061;
const STATUS: i32 = 1070;
const DISCONNECT: i32 = 1080;
const SECONDARY: i32 = 1081;
const PRIMARY: i32 = 1082;

const OPEN: u32 = WM_APP + 1;
const TRAY: u32 = WM_APP + 2;
const ARRANGE: u32 = WM_APP + 3;
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;
const MENU_SETTINGS: usize = 2001;
const MENU_FOLDER: usize = 2002;
const MENU_RECOVERY: usize = 2003;
const MENU_SYNC: usize = 2004;
const MENU_PAUSE: usize = 2005;
const MENU_QUIT: usize = 2006;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    Setup,
    Renew,
    Verify,
    Settings,
}

impl Stage {
    fn read(view: &View) -> Self {
        if view.challenge {
            Self::Verify
        } else if view.pair.is_none() {
            Self::Setup
        } else if view.needs_login {
            Self::Renew
        } else {
            Self::Settings
        }
    }
}

struct App {
    directory: PathBuf,
    sender: service::Sender,
    updates: RefCell<watch::Receiver<View>>,
    stage: Cell<Option<Stage>>,
    icon: HICON,
    taskbar_created: u32,
    in_tray: Cell<bool>,
    heading_font: Cell<*mut std::ffi::c_void>,
}

pub fn bring_forward() -> bool {
    let window = unsafe { FindWindowW(wide("#32770").as_ptr(), wide("Altus Sync").as_ptr()) };
    !window.is_null() && unsafe { PostMessageW(window, OPEN, 0, 0) } != 0
}

pub fn show_error(window: HWND, message: &str) {
    unsafe {
        MessageBoxW(
            window,
            wide(message).as_ptr(),
            wide("Altus Sync").as_ptr(),
            MB_OK | MB_ICONERROR,
        );
    }
}

pub fn run(directory: PathBuf, background: bool) -> Result<()> {
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok()?;
    }
    let result = run_window(directory, background);
    unsafe { CoUninitialize() };
    result
}

fn run_window(directory: PathBuf, background: bool) -> Result<()> {
    let instance = unsafe { GetModuleHandleW(null()) };
    let icon = unsafe {
        LoadImageW(
            instance,
            resource(1),
            IMAGE_ICON,
            GetSystemMetrics(SM_CXSMICON),
            GetSystemMetrics(SM_CYSMICON),
            LR_SHARED,
        )
    };
    ensure!(
        !icon.is_null(),
        "Could not load the Altus notification icon."
    );

    let (sender, updates, worker) = service::launch(directory.clone());
    let app = App {
        directory,
        sender,
        updates: RefCell::new(updates),
        stage: Cell::new(None),
        icon,
        taskbar_created: unsafe { RegisterWindowMessageW(wide("TaskbarCreated").as_ptr()) },
        in_tray: Cell::new(false),
        heading_font: Cell::new(null_mut()),
    };
    let window = unsafe {
        CreateDialogParamW(
            instance,
            resource(RESOURCE),
            null_mut(),
            Some(dialog_proc),
            (&raw const app) as LPARAM,
        )
    };
    let result = if window.is_null() {
        Err(io::Error::last_os_error().into())
    } else {
        if !background || !app.in_tray.get() {
            reveal(window);
        }
        message_loop(window)
    };
    app.sender.send(Command::Quit);
    let _ = worker.join();
    result
}

fn resource(id: u16) -> *const u16 {
    // Win32 encodes integer resource IDs in the low word of this argument.
    std::ptr::without_provenance(usize::from(id))
}

fn message_loop(window: HWND) -> Result<()> {
    let mut message: MSG = unsafe { zeroed() };
    loop {
        match unsafe { GetMessageW(&mut message, null_mut(), 0, 0) } {
            0 => return Ok(()),
            -1 => {
                unsafe { DestroyWindow(window) };
                return Err(io::Error::last_os_error().into());
            }
            _ => unsafe {
                if IsDialogMessageW(window, &message) == 0 {
                    TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            },
        }
    }
}

fn reveal(window: HWND) {
    unsafe {
        ShowWindow(
            window,
            if IsIconic(window) != 0 {
                SW_RESTORE
            } else {
                SW_SHOW
            },
        );
        SetForegroundWindow(window);
    }
}

fn set(window: HWND, id: i32, value: impl AsRef<std::ffi::OsStr>) {
    unsafe {
        SetDlgItemTextW(window, id, wide(value).as_ptr());
    }
}

fn get(window: HWND, id: i32) -> OsString {
    let control = unsafe { GetDlgItem(window, id) };
    let length = unsafe { GetWindowTextLengthW(control) };
    let mut data = vec![0; (length + 1) as usize];
    let count = unsafe { GetWindowTextW(control, data.as_mut_ptr(), length + 1) };
    OsString::from_wide(&data[..count as usize])
}

fn shown(window: HWND, ids: &[i32], visible: bool) {
    for &id in ids {
        unsafe {
            ShowWindow(
                GetDlgItem(window, id),
                if visible { SW_SHOW } else { SW_HIDE },
            );
        }
    }
}

fn enabled(window: HWND, ids: &[i32], enabled: bool) {
    for &id in ids {
        unsafe {
            EnableWindow(GetDlgItem(window, id), enabled.into());
        }
    }
}

fn mode(window: HWND) -> Mode {
    match unsafe { SendDlgItemMessageW(window, MODE, CB_GETCURSEL, 0, 0) } {
        1 => Mode::Receive,
        _ => Mode::TwoWay,
    }
}

fn mode_help(window: HWND) {
    set(
        window,
        MODE_HELP,
        match mode(window) {
            Mode::TwoWay => "Additions, edits, and deletions sync in both directions.",
            Mode::Receive => "This folder follows the server. Local changes go to Recovered Files.",
        },
    );
}

fn arrange(window: HWND, stage: Stage) {
    unsafe {
        let mut frame = RECT::default();
        let mut client = RECT::default();
        let mut normal = RECT {
            bottom: 236,
            ..Default::default()
        };
        let mut monitor = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        GetWindowRect(window, &mut frame);
        GetClientRect(window, &mut client);
        MapDialogRect(window, &mut normal);
        let chrome = frame.bottom - frame.top - client.bottom;
        let work = (GetMonitorInfoW(
            MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST),
            &mut monitor,
        ) != 0)
            .then_some(monitor.rcWork);
        let compact = work.is_some_and(|area| normal.bottom + chrome > area.bottom - area.top);
        let (first, gap) = if compact { (32, 27) } else { (42, 31) };
        let account = first + gap;
        let folder = if stage == Stage::Settings {
            account
        } else {
            account + gap
        };
        let policy = folder + gap;
        let footer = match stage {
            Stage::Setup | Stage::Settings => policy + 48,
            Stage::Renew => account + 39,
            Stage::Verify => first + 38,
        };
        for (id, x, y) in [
            (1010, 17, first),
            (SERVER, 17, first + 11),
            (1020, 17, account),
            (USER, 17, account + 11),
            (1030, 166, account),
            (PASSWORD, 166, account + 11),
            (1040, 17, folder),
            (FOLDER, 17, folder + 11),
            (BROWSE, 234, folder + 11),
            (1050, 17, policy),
            (MODE, 17, policy + 11),
            (AUTOSTART, 170, policy + 12),
            (MODE_HELP, 17, policy + 28),
            (1060, 17, first),
            (CODE, 17, first + 11),
            (1071, 17, footer),
            (STATUS, 17, footer + 6),
            (DISCONNECT, 17, footer + 31),
            (SECONDARY, 149, footer + 31),
            (PRIMARY, 230, footer + 31),
        ] {
            let mut position = RECT {
                left: x,
                top: y,
                ..Default::default()
            };
            MapDialogRect(window, &mut position);
            SetWindowPos(
                GetDlgItem(window, id),
                null_mut(),
                position.left,
                position.top,
                0,
                0,
                SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
            );
        }
        let mut desired = RECT {
            bottom: footer + 53,
            ..Default::default()
        };
        if MapDialogRect(window, &mut desired) != 0 {
            let height = chrome + desired.bottom;
            let width = frame.right - frame.left;
            let (x, y) = work.map_or((frame.left, frame.top), |area| {
                (
                    frame.left.min(area.right - width).max(area.left),
                    frame.top.min(area.bottom - height).max(area.top),
                )
            });
            SetWindowPos(
                window,
                null_mut(),
                x,
                y,
                width,
                height,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
        }
    }
}

impl App {
    fn view(&self) -> View {
        self.updates.borrow().borrow().clone()
    }

    fn refresh(&self, window: HWND, force: bool) {
        let view = {
            let mut inbox = self.updates.borrow_mut();
            if !force && !inbox.has_changed().unwrap_or(false) {
                return;
            }
            inbox.borrow_and_update().clone()
        };
        let stage = Stage::read(&view);
        let changed = self.stage.replace(Some(stage)) != Some(stage);
        let syncing = stage == Stage::Settings && view.ready;
        if syncing {
            unsafe {
                SendDlgItemMessageW(
                    window,
                    MODE,
                    CB_SETCURSEL,
                    usize::from(view.settings.mode == Mode::Receive),
                    0,
                );
            }
            mode_help(window);
            set(
                window,
                SECONDARY,
                if view.settings.paused {
                    "&Resume"
                } else {
                    "&Pause"
                },
            );
        }
        unsafe {
            CheckDlgButton(
                window,
                AUTOSTART,
                if view.autostart {
                    BST_CHECKED
                } else {
                    BST_UNCHECKED
                },
            );
        }
        enabled(
            window,
            &[PRIMARY],
            view.ready && !view.busy_auth && (!syncing || !view.settings.paused),
        );
        enabled(window, &[SERVER], view.ready && !view.busy_auth);
        enabled(
            window,
            &[
                FOLDER, BROWSE, USER, PASSWORD, MODE, CODE, SECONDARY, AUTOSTART, DISCONNECT,
            ],
            view.ready && !view.busy_auth,
        );
        if changed {
            self.layout(window, &view, stage);
        }
        set(window, STATUS, &view.status);
        self.notify(window, NIM_MODIFY, &view.status);
    }

    fn layout(&self, window: HWND, view: &View, stage: Stage) {
        let setup = stage == Stage::Setup;
        let verify = stage == Stage::Verify;
        let settings = stage == Stage::Settings;
        shown(window, &[1010, SERVER], !verify);
        shown(
            window,
            &[1020, USER, 1030, PASSWORD],
            setup || stage == Stage::Renew,
        );
        shown(
            window,
            &[1040, FOLDER, BROWSE, 1050, MODE, MODE_HELP],
            setup || settings,
        );
        shown(window, &[1060, CODE], verify);
        shown(window, &[AUTOSTART], setup || settings);
        shown(window, &[SECONDARY], verify || settings);
        shown(window, &[DISCONNECT], settings || stage == Stage::Renew);
        set(
            window,
            TITLE,
            match stage {
                Stage::Setup => "Connect your library",
                Stage::Verify => "Verify your sign-in",
                Stage::Renew => "Reconnect your library",
                Stage::Settings => "Sync settings",
            },
        );
        set(
            window,
            BROWSE,
            if settings {
                "&Open folder"
            } else {
                "&Browse..."
            },
        );
        set(
            window,
            PRIMARY,
            match stage {
                Stage::Setup => "&Connect",
                Stage::Renew => "&Sign in",
                Stage::Verify => "&Verify",
                Stage::Settings => "&Sync now",
            },
        );
        if verify {
            set(window, SECONDARY, "&Back");
        }
        if let Some(pair) = &view.pair {
            set(window, SERVER, &pair.address);
            set(window, FOLDER, pair.root.path.as_os_str());
        }
        unsafe {
            SendDlgItemMessageW(window, SERVER, EM_SETREADONLY, usize::from(!setup), 0);
            SendDlgItemMessageW(window, FOLDER, EM_SETREADONLY, usize::from(settings), 0);
            let focus = match stage {
                Stage::Setup => SERVER,
                Stage::Verify => CODE,
                Stage::Renew => USER,
                Stage::Settings => BROWSE,
            };
            SetFocus(GetDlgItem(window, focus));
        }
        if settings {
            unsafe {
                let folder = GetDlgItem(window, FOLDER);
                let end = GetWindowTextLengthW(folder);
                SendMessageW(folder, EM_SETSEL, end as usize, end as isize);
                SendMessageW(folder, EM_SCROLLCARET, 0, 0);
            }
        }
        arrange(window, stage);
        mode_help(window);
    }

    fn notify(&self, window: HWND, action: u32, status: &str) {
        let mut data: NOTIFYICONDATAW = unsafe { zeroed() };
        data.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
        data.hWnd = window;
        data.uID = 1;
        data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
        data.uCallbackMessage = TRAY;
        data.hIcon = self.icon;
        let label = format!("Altus Sync — {status}");
        let mut offset = 0;
        for ch in label.chars() {
            if offset + ch.len_utf16() >= data.szTip.len() {
                break;
            }
            ch.encode_utf16(&mut data.szTip[offset..]);
            offset += ch.len_utf16();
        }
        let success = unsafe { Shell_NotifyIconW(action, &data) } != 0;
        if action == NIM_ADD && success {
            data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
            unsafe {
                Shell_NotifyIconW(NIM_SETVERSION, &data);
            }
        }
        if action == NIM_ADD || action == NIM_DELETE {
            self.in_tray.set(action == NIM_ADD && success);
        }
    }

    fn menu(&self, window: HWND, mut point: POINT) {
        let view = self.view();
        let menu = unsafe { CreatePopupMenu() };
        if menu.is_null() {
            return;
        }
        let paired = view.pair.is_some();
        unsafe {
            append(menu, 0, &tray_summary(&view), false);
            AppendMenuW(menu, MF_SEPARATOR, 0, null());
            append(
                menu,
                MENU_SYNC,
                "&Sync now",
                paired && !view.settings.paused && !view.needs_login,
            );
            append(
                menu,
                MENU_PAUSE,
                if view.settings.paused {
                    "&Resume"
                } else {
                    "&Pause"
                },
                paired && !view.needs_login,
            );
            append(menu, MENU_FOLDER, "&Open sync folder", paired);
            append(menu, MENU_RECOVERY, "Open &recovered files", paired);
            AppendMenuW(menu, MF_SEPARATOR, 0, null());
            append(menu, MENU_SETTINGS, "S&ettings...", true);
            append(menu, MENU_QUIT, "&Quit Altus Sync", true);
            if point.x == -1 && point.y == -1 {
                GetCursorPos(&mut point);
            }
            SetForegroundWindow(window);
        }
        let picked = unsafe {
            TrackPopupMenu(
                menu,
                TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
                point.x,
                point.y,
                0,
                window,
                null(),
            )
        };
        unsafe {
            DestroyMenu(menu);
            PostMessageW(window, WM_NULL, 0, 0);
        }
        self.notify(window, NIM_SETFOCUS, &view.status);
        match picked as usize {
            MENU_SYNC => self.sender.send(Command::Sync),
            MENU_PAUSE => self.sender.send(Command::Pause),
            MENU_FOLDER => self.open_folder(window, false),
            MENU_RECOVERY => self.open_folder(window, true),
            MENU_SETTINGS => reveal(window),
            MENU_QUIT => unsafe {
                DestroyWindow(window);
            },
            _ => (),
        }
    }

    fn open_folder(&self, window: HWND, recovery: bool) {
        if let Some(pair) = self.view().pair {
            let path = if recovery {
                self.directory.join("Recovered Files")
            } else {
                pair.root.path
            };
            if !path.is_dir() {
                show_error(
                    window,
                    "This folder is unavailable. Reconnect the drive and try again.",
                );
            } else if let Err(error) = std::process::Command::new("explorer.exe").arg(path).spawn()
            {
                show_error(
                    window,
                    &format!("File Explorer could not open the folder. {error}"),
                );
            }
        }
    }

    fn primary(&self, window: HWND, stage: Stage, view: &View) {
        if !view.ready || view.busy_auth {
            return;
        }
        let command = match stage {
            Stage::Verify => {
                let code = get(window, CODE).to_string_lossy().trim().to_string();
                if code.len() != 6 || !code.bytes().all(|c| c.is_ascii_digit()) {
                    set(
                        window,
                        STATUS,
                        "Enter the six digits from your authenticator.",
                    );
                    return;
                }
                set(window, CODE, "");
                Command::Verify(code)
            }
            Stage::Setup | Stage::Renew => {
                let address = get(window, SERVER).to_string_lossy().trim().to_string();
                let user = get(window, USER).to_string_lossy().trim().to_string();
                let password = get(window, PASSWORD).to_string_lossy().into_owned();
                let root = PathBuf::from(get(window, FOLDER));
                if address.is_empty()
                    || user.is_empty()
                    || password.is_empty()
                    || root.as_os_str().is_empty()
                {
                    let hint = if stage == Stage::Setup {
                        "Enter your server and account details, then choose an empty folder."
                    } else {
                        "Enter the username and password for this folder’s account."
                    };
                    set(window, STATUS, hint);
                    return;
                }
                set(window, PASSWORD, "");
                Command::SignIn {
                    address,
                    user,
                    password,
                    root,
                    mode: mode(window),
                }
            }
            Stage::Settings => {
                if !view.settings.paused {
                    self.sender.send(Command::Sync);
                }
                return;
            }
        };
        enabled(window, &[PRIMARY, SECONDARY], false);
        set(window, STATUS, "Signing in…");
        self.sender.send(command);
    }

    fn command(&self, window: HWND, id: i32, notification: u32) {
        let view = self.view();
        let stage = Stage::read(&view);
        if id == MODE && notification == CBN_SELCHANGE {
            mode_help(window);
            if stage == Stage::Settings && mode(window) != view.settings.mode {
                self.sender.send(Command::Mode(mode(window)));
            }
            return;
        }
        if notification != BN_CLICKED || !view.ready || view.busy_auth {
            return;
        }
        match id {
            BROWSE if stage == Stage::Setup => match pick_folder(window) {
                Ok(Some(path)) => set(window, FOLDER, path.as_os_str()),
                Ok(None) => (),
                Err(error) => show_error(
                    window,
                    &format!("Could not open the folder picker. {error:#}"),
                ),
            },
            BROWSE if stage == Stage::Settings => self.open_folder(window, false),
            PRIMARY | IDOK => self.primary(window, stage, &view),
            SECONDARY if stage == Stage::Verify => {
                set(window, CODE, "");
                self.sender.send(Command::Back);
            }
            SECONDARY if stage == Stage::Settings => self.sender.send(Command::Pause),
            AUTOSTART if matches!(stage, Stage::Setup | Stage::Settings) => {
                let checked = unsafe { IsDlgButtonChecked(window, AUTOSTART) } == BST_CHECKED;
                self.sender.send(Command::Autostart(checked));
            }
            DISCONNECT if view.pair.is_some() => {
                let confirmed = unsafe {
                    MessageBoxW(window,
                        wide("Stop syncing this folder and remove your saved sign-in? Your local and server files will still be available.").as_ptr(),
                        wide("Disconnect Altus Sync?").as_ptr(),
                        MB_OKCANCEL | MB_ICONQUESTION | MB_DEFBUTTON2)
                } == IDOK;
                if confirmed {
                    self.sender.send(Command::Disconnect);
                    set(window, FOLDER, "");
                    set(window, PASSWORD, "");
                }
            }
            _ => (),
        }
    }
}

fn tray_summary(view: &View) -> String {
    let status: String = view
        .status
        .chars()
        .take(78)
        .map(|c| {
            if matches!(c, '\t' | '\r' | '\n') {
                ' '
            } else {
                c
            }
        })
        .collect();
    status.replace('&', "&&")
}

unsafe fn append(menu: HMENU, id: usize, label: &str, enabled: bool) {
    unsafe {
        AppendMenuW(
            menu,
            MF_STRING | if enabled { 0 } else { MF_GRAYED },
            id,
            wide(label).as_ptr(),
        );
    }
}

fn pick_folder(window: HWND) -> Result<Option<PathBuf>> {
    unsafe {
        let dialog: IFileDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(
            dialog.GetOptions()? | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST,
        )?;
        dialog.SetTitle(windows::core::w!("Choose an empty sync folder"))?;
        match dialog.Show(Some(ComWindow(window))) {
            Err(error) if error.code() == HRESULT(0x800704C7u32 as i32) => return Ok(None),
            done => done?,
        }
        let item = dialog.GetResult()?;
        let path = item.GetDisplayName(SIGDN_FILESYSPATH)?;
        let result = Path::new(&OsString::from_wide(path.as_wide())).to_path_buf();
        CoTaskMemFree(Some(path.0.cast()));
        Ok(Some(result))
    }
}

fn heading(window: HWND, app: &App) {
    let dpi = unsafe { windows_sys::Win32::UI::HiDpi::GetDpiForWindow(window) }.max(96);
    let font = unsafe {
        CreateFontW(
            -((17 * dpi) as i32 / 72),
            0,
            0,
            0,
            600,
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            0,
            wide("Segoe UI").as_ptr(),
        )
    };
    if !font.is_null() {
        unsafe {
            SendDlgItemMessageW(window, TITLE, WM_SETFONT, font as usize, 1);
        }
        let previous = app.heading_font.replace(font.cast());
        if !previous.is_null() {
            unsafe {
                DeleteObject(previous);
            }
        }
    }
}

unsafe extern "system" fn dialog_proc(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> isize {
    if message == WM_INITDIALOG {
        unsafe {
            SetWindowLongPtrW(window, GWLP_USERDATA, l);
        }
    }
    let pointer = unsafe { GetWindowLongPtrW(window, GWLP_USERDATA) } as *const App;
    let Some(app) = (unsafe { pointer.as_ref() }) else {
        return 0;
    };
    match message {
        WM_INITDIALOG => {
            unsafe {
                SendMessageW(window, WM_SETICON, ICON_SMALL as usize, app.icon as LPARAM);
                SendDlgItemMessageW(
                    window,
                    MODE,
                    CB_ADDSTRING,
                    0,
                    wide("Two-way sync").as_ptr() as LPARAM,
                );
                SendDlgItemMessageW(
                    window,
                    MODE,
                    CB_ADDSTRING,
                    0,
                    wide("Receive only").as_ptr() as LPARAM,
                );
                SendDlgItemMessageW(window, MODE, CB_SETCURSEL, 0, 0);
                SendDlgItemMessageW(window, CODE, EM_LIMITTEXT, 6, 0);
                SendDlgItemMessageW(window, SERVER, EM_LIMITTEXT, 2048, 0);
                SendDlgItemMessageW(
                    window,
                    SERVER,
                    EM_SETCUEBANNER,
                    1,
                    wide("https://your-server").as_ptr() as LPARAM,
                );
                SetTimer(window, 1, 180, None);
            }
            heading(window, app);
            app.refresh(window, true);
            app.notify(window, NIM_ADD, &app.view().status);
            0
        }
        WM_TIMER => {
            app.refresh(window, false);
            1
        }
        WM_COMMAND if (w & 0xffff) as i32 == IDCANCEL => {
            unsafe {
                PostMessageW(window, WM_CLOSE, 0, 0);
            }
            1
        }
        WM_COMMAND => {
            app.command(window, (w & 0xffff) as i32, ((w >> 16) & 0xffff) as u32);
            1
        }
        WM_DPICHANGED => {
            heading(window, app);
            unsafe {
                PostMessageW(window, ARRANGE, 0, 0);
            }
            0
        }
        ARRANGE => {
            if let Some(stage) = app.stage.get() {
                arrange(window, stage);
            }
            1
        }
        WM_CLOSE => {
            unsafe {
                if app.in_tray.get() {
                    ShowWindow(window, SW_HIDE);
                } else {
                    DestroyWindow(window);
                }
            }
            1
        }
        WM_DESTROY => {
            app.notify(window, NIM_DELETE, "");
            app.sender.send(Command::Quit);
            unsafe {
                KillTimer(window, 1);
                let font = app.heading_font.replace(null_mut());
                if !font.is_null() {
                    DeleteObject(font);
                }
                PostQuitMessage(0);
            }
            1
        }
        OPEN => {
            reveal(window);
            1
        }
        TRAY => {
            match l as u32 & 0xffff {
                WM_CONTEXTMENU | WM_RBUTTONUP => app.menu(
                    window,
                    POINT {
                        x: (w as i16).into(),
                        y: ((w >> 16) as i16).into(),
                    },
                ),
                NIN_SELECT | NIN_KEYSELECT | WM_LBUTTONUP => reveal(window),
                _ => (),
            }
            1
        }
        other if other == app.taskbar_created => {
            app.notify(window, NIM_ADD, &app.view().status);
            1
        }
        _ => 0,
    }
}
