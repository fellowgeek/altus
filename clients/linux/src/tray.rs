use crate::service::View;
use ksni::{MenuItem, Tray, TrayMethods, menu::StandardItem};
use std::sync::mpsc::Sender;
use tokio::sync::watch;

#[derive(Clone, Copy)]
pub enum Action {
    Open,
    Sync,
    Pause,
    Settings,
    Quit,
}
struct Indicator {
    actions: Sender<Action>,
    view: View,
}
impl Indicator {
    fn item(&self, label: &str, icon: &str, enabled: bool, action: Action) -> MenuItem<Self> {
        StandardItem {
            label: label.into(),
            // Let the menu host tint each action with the same foreground color.
            icon_name: format!("{icon}-symbolic"),
            enabled,
            activate: Box::new(move |tray: &mut Self| {
                let _ = tray.actions.send(action);
            }),
            ..Default::default()
        }
        .into()
    }
}
impl Tray for Indicator {
    fn id(&self) -> String {
        "org.altus.Sync".into()
    }
    fn title(&self) -> String {
        "Altus Sync".into()
    }
    fn icon_name(&self) -> String {
        // The shell paints this gear with the panel foreground, independently of the menu.
        "preferences-system-symbolic".into()
    }
    fn activate(&mut self, _: i32, _: i32) {
        let _ = self.actions.send(Action::Settings);
    }
    fn watcher_offline(&self, _: ksni::OfflineReason) -> bool {
        true
    }
    fn menu(&self) -> Vec<MenuItem<Self>> {
        let paired = self.view.pair.is_some();
        let (pause_label, pause_icon) = if self.view.settings.paused {
            ("Resume", "media-playback-start")
        } else {
            ("Pause", "media-playback-pause")
        };
        vec![
            StandardItem {
                label: self.view.message.clone(),
                enabled: false,
                ..Default::default()
            }
            .into(),
            MenuItem::Separator,
            self.item("Open Sync Folder", "folder-open", paired, Action::Open),
            self.item(
                "Sync Now",
                "view-refresh",
                paired && !self.view.settings.paused,
                Action::Sync,
            ),
            self.item(pause_label, pause_icon, paired, Action::Pause),
            MenuItem::Separator,
            self.item("Settings", "preferences-system", true, Action::Settings),
            self.item("Quit", "application-exit", true, Action::Quit),
        ]
    }
}
pub async fn serve(actions: Sender<Action>, mut updates: watch::Receiver<View>) {
    let tray = Indicator {
        actions,
        view: updates.borrow().clone(),
    };
    // The GTK application remains activatable with or without a tray host.
    let Ok(handle) = tray.assume_sni_available(true).spawn().await else {
        return;
    };
    while updates.changed().await.is_ok() {
        let view = updates.borrow_and_update().clone();
        handle.update(move |tray| tray.view = view).await;
    }
}
