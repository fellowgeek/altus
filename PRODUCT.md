# Altus product conventions

<!-- impeccable:product-schema 1 -->

## Platform

The responsive web client is the primary interface for a self-hosted personal library. The Windows, Linux, and Mac clients sync the library to a local folder. On Android, iPhone, and iPad, people can save selected Favorites offline. [Client guides](README.md#connect-your-devices)

## Stack

The server uses PHP, ohCRUD, and SQLite. The cloud browser uses semantic HTML, vanilla CSS and JavaScript, and self-hosted Material Symbols. The Windows and Linux apps share a Rust sync engine and use Win32 and GTK4 for their native interfaces. The Mac app is native Swift. The mobile apps bundle the same web interface. Swift supplies the iOS integrations and Java supplies the Android integrations.

## Users

Altus is for people who want to keep a personal collection of documents, photos, or media on a computer they control. Operators may import existing directories directly or connect more than one device to the same library.

## Product Purpose

Let someone find, open, and organize a file from any connected client while keeping its name and folder structure usable on the server. Every cloud-enabled account on a server shares that file tree. Credentials and two-factor settings belong to each account.

## Positioning

Quick Sync indexes changes made directly on disk. Each desktop client synchronizes a complete folder, while the mobile client downloads selected Favorites for offline use. [Architecture](ARCHITECTURE.md)

## Mode

Operate

## Confirmed Conventions & Constraints

- Keep file actions easy to scan in either the table or grid view.
- Use a persistent sidebar on large screens and a drawer on small screens. Show storage usage alongside navigation.
- Use CSS custom properties for light and dark appearances, selectable accents, and feedback. Keep Material Symbols consistent across the web interface. [Design system](DESIGN.md)
