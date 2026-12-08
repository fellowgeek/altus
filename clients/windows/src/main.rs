#![windows_subsystem = "windows"]

mod platform;
mod service;
mod window;

fn main() {
    let result = (|| {
        let background = std::env::args_os().any(|argument| argument == "--background");
        let directory = platform::state_directory()?;
        let _instance = match platform::lock(&directory) {
            Err(_) if window::bring_forward() => return Ok(()),
            result => result?,
        };
        window::run(directory, background)
    })();
    if let Err(error) = result {
        window::show_error(std::ptr::null_mut(), &format!("{error:#}"));
    }
}
