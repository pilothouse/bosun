/// The user's own ghostty config files: the ones `ghostty_config_load_default_files` reads on macOS
/// (ghostty 1.3), in load order. That is the XDG pair, then the Application Support pair. Each
/// `config` is the pre-1.3 name of its `config.ghostty` sibling, and ghostty loads whichever exist.
/// Bosun never loads `config-file` includes (it doesn't call `ghostty_config_load_recursive_files`),
/// so these are all the user files a Bosun terminal config reads. Their stamp keys the tinted-config
/// cache (#158), so a config edit reaches the next colored pane.
public enum GhosttyConfigFiles {
    /// `xdgConfigHome` is `$XDG_CONFIG_HOME`. Like ghostty, nil or empty falls back to `home/.config`.
    /// `applicationSupport` is the user's Application Support folder.
    public static func defaultPaths(xdgConfigHome: String?, home: String, applicationSupport: String) -> [String] {
        let configHome = xdgConfigHome.flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        let xdg = configHome + "/ghostty"
        let support = applicationSupport + "/com.mitchellh.ghostty"
        return [xdg + "/config", xdg + "/config.ghostty", support + "/config", support + "/config.ghostty"]
    }
}
