/// The miniplayer's size on Linux, in logical pixels.
///
/// Windows asks for a 320 × 340 window, whose outer size includes the
/// invisible resize frame a hidden title bar keeps on the left, right and
/// bottom. On Linux the requested size is the content itself, the compositor
/// drawing any border outside it. 260 × 260 was picked by eye on Hyprland to
/// look like the Windows miniplayer. It is also the miniplayer's minimum size
/// (see enterDesktopMiniMode).
const kLinuxMiniWidth = 260;
const kLinuxMiniHeight = 260;
