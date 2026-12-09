use std::sync::OnceLock;

/// Text the core writes where the user reads it (why a program didn't start, the marker between
/// a runner's runs). `key` is the English text with `%@` for each of `args`, as Swift's `L` keys
/// it; the user's language is the process's, as Swift's `String(localized:)` follows it.
pub(crate) fn l(key: &str, args: &[&str]) -> String {
    static PORTUGUESE: OnceLock<bool> = OnceLock::new();
    let portuguese = *PORTUGUESE.get_or_init(|| portuguese(&preferred_languages()));
    fill(if portuguese { translate(key).unwrap_or(key) } else { key }, args)
}

fn fill(template: &str, args: &[&str]) -> String {
    let mut parts = template.split("%@");
    let mut out = parts.next().unwrap_or_default().to_string();
    for (part, arg) in parts.zip(args.iter().chain(std::iter::repeat(&""))) {
        out.push_str(arg);
        out.push_str(part);
    }
    out
}

/// The first language the user listed that the core has text for: `pt` (any region) or English.
fn portuguese(languages: &[String]) -> bool {
    languages.iter().map(|language| language.to_lowercase()).find(|language| language.starts_with("pt") || language.starts_with("en")).is_some_and(|language| language.starts_with("pt"))
}

/// POSIX locale variables in their order of precedence, then (macOS) the system's language list.
fn preferred_languages() -> Vec<String> {
    for name in ["LC_ALL", "LC_MESSAGES", "LANG"] {
        if let Some(value) = std::env::var(name).ok().filter(|value| !value.is_empty() && value != "C" && value != "POSIX") {
            return vec![value];
        }
    }
    if cfg!(target_os = "macos") {
        // `("pt-BR", en)`: one language per line, quoted or not.
        let listed = std::process::Command::new("defaults").args(["read", "-g", "AppleLanguages"]).output().map(|out| String::from_utf8_lossy(&out.stdout).into_owned()).unwrap_or_default();
        return listed.lines().map(|line| line.trim().trim_matches(|c| "(),\" ".contains(c)).to_string()).filter(|line| !line.is_empty()).collect();
    }
    Vec::new()
}

/// `Resources/pt-BR.lproj/Localizable.strings`, which this table mirrors.
fn translate(key: &str) -> Option<&'static str> {
    Some(match key {
        "This worktree no longer exists on disk." => "Esta worktree não existe mais no disco.",
        "Could not find “%@” in your PATH." => "Não encontrei “%@” no seu PATH.",
        "Unknown agent “%@”." => "Agente desconhecido “%@”.",
        "This folder no longer exists on disk." => "Esta pasta não existe mais no disco.",
        "restarted" => "reiniciado",
        "%@ is not installed. Install it in a terminal with “%@”, then click this card." => "%@ não está instalado. Instale num terminal com “%@” e depois clique neste card.",
        "The repository has no commits yet. Make a first commit, then add worktrees." => "O repositório ainda não tem commits. Faça um primeiro commit e depois adicione worktrees.",
        "the branch %@" => "a branch %@",
        "Left in place: %@." => "Mantido no lugar: %@.",
        "git took too long and was stopped." => "O git demorou demais e foi interrompido.",
        "Couldn't reach %@. It may be offline." => "Não foi possível falar com %@. Ele pode estar offline.",
        "origin has no branch to start %@ from. Push one, then try again." => "O origin não tem branch de onde começar %@. Envie uma e tente de novo.",
        "%@ can't sign in to this repository's server. Set up git credentials on that host (an SSH key or a credential helper), then try again." => "%@ não consegue se autenticar no servidor deste repositório. Configure as credenciais do git nesse host (uma chave SSH ou um credential helper) e tente de novo.",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn langs(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn picks_portuguese_only_when_it_comes_first() {
        assert!(portuguese(&langs(&["pt_BR.UTF-8"])));
        assert!(portuguese(&langs(&["pt-BR", "en"])));
        assert!(!portuguese(&langs(&["en_US.UTF-8"])));
        assert!(!portuguese(&langs(&["en", "pt-BR"])));
        assert!(portuguese(&langs(&["fr", "pt-PT"])));
        assert!(!portuguese(&[]));
    }

    #[test]
    fn fills_placeholders_and_translates_every_swift_key() {
        assert_eq!(fill("%@ is not installed (“%@”).", &["Codex", "npm i"]), "Codex is not installed (“npm i”).");
        assert_eq!(translate("Unknown agent “%@”.").map(|t| fill(t, &["x"])).as_deref(), Some("Agente desconhecido “x”."));
        assert_eq!(translate("restarted"), Some("reiniciado"));
        assert_eq!(translate("not a key"), None);
        let strings = include_str!("../../../../Sources/Orchestration/Resources/pt-BR.lproj/Localizable.strings");
        for line in strings.lines().filter(|line| line.starts_with('"')) {
            let (key, value) = line.trim_end_matches(';').split_once("\" = \"").unwrap();
            assert_eq!(translate(&key[1..]), Some(&value[..value.len() - 1]), "{key}");
        }
    }
}
