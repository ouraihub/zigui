//! Resource limits for extension packages and the installed inventory.

/// Installed packages per config directory.
pub const max_packages = 64;
/// Files read from one package, including the manifest and license.
pub const max_files = 256;
/// Sum of all files read from one package.
pub const max_package_bytes = 16 << 20;
/// One JSON, TOML or query file.
pub const max_data_bytes = 1 << 20;
/// A generated icon family can contain several variants in one JSON file.
pub const max_icon_theme_bytes = 2 << 20;
pub const max_icon_theme_files = 16;
pub const max_manifest_bytes = 64 << 10;
pub const max_license_bytes = 64 << 10;
pub const max_index_bytes = 4 << 20;
/// Directory levels below the package root in a declared path.
pub const max_path_depth = 8;
/// Entries examined when scanning one package directory.
pub const max_scan_entries = 512;
/// Icon theme resources (SVG files) in one package, counted separately from data files.
pub const max_icon_files = 8192;
/// One icon resource.
pub const max_icon_bytes = 256 << 10;
