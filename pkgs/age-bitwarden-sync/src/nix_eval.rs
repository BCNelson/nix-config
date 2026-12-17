use anyhow::{Context, Result};
use serde::Deserialize;
use std::path::Path;
use std::process::Command;
use tracing::{debug, info, warn};

use crate::models::{AgeSecret, BitwardenConfig};

pub struct NixEvaluator {
    flake_path: String,
    host_filter: Vec<String>,
}

/// Everything a run needs from the flake, gathered by a single `nix eval`.
///
/// `builtins.getFlake` on this checkout copies the (usually dirty, git-crypt
/// filtered) tree into the store, which costs minutes. Earlier versions paid
/// that once for the master identities, once for discovery and once more per
/// secret to re-resolve its path, so a 12-secret run spent ~10 minutes in Nix
/// before the first FIDO prompt. Do it exactly once.
pub struct Evaluation {
    pub secrets: Vec<AgeSecret>,
    /// Paths of the master identity files in the working tree.
    pub master_identities: Vec<String>,
}

#[derive(Deserialize)]
struct RawEvaluation {
    out_path: String,
    master_identities: Vec<String>,
    secrets: Vec<RawSecret>,
}

#[derive(Deserialize)]
struct RawSecret {
    hostname: String,
    attribute_name: String,
    rekey_file: String,
    bitwarden: serde_json::Value,
}

impl NixEvaluator {
    pub fn new_with_filter(flake_path: String, host_filter: Vec<String>) -> Self {
        let absolute_path = std::fs::canonicalize(&flake_path)
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or(flake_path);

        info!("Using flake path: {}", absolute_path);
        if !host_filter.is_empty() {
            info!("Filtering to hosts: {:?}", host_filter);
        }
        Self { flake_path: absolute_path, host_filter }
    }

    pub fn evaluate(&self) -> Result<Evaluation> {
        info!("Evaluating NixOS configurations to find secrets (one evaluation)...");

        let hosts_expr = if self.host_filter.is_empty() {
            "builtins.attrNames flake.nixosConfigurations".to_string()
        } else {
            format!("{:?}", self.host_filter)
        };

        // A bare path makes getFlake use `path:`, which copies the whole
        // directory -- untracked Rust `target/` dirs included (3.2 GB here,
        // ~2.5 min) -- where `git+file:` copies only tracked files (~3 s), the
        // same view `nix build .#...` gets.
        let flake_ref = if Path::new(&self.flake_path).join(".git").exists() {
            format!("git+file://{}", self.flake_path)
        } else {
            format!("path:{}", self.flake_path)
        };

        let nix_expr = format!(
            r#"
            let
              flake = builtins.getFlake "{flake}";
              hosts = {hosts};
              str = p: builtins.unsafeDiscardStringContext (toString p);

              getHostSecrets = hostname:
                let
                  secrets = flake.nixosConfigurations.${{hostname}}.config.age.secrets or {{}};
                  withBitwarden = builtins.filter
                    (name: (secrets.${{name}}.bitwarden or null) != null)
                    (builtins.attrNames secrets);
                in map (name: {{
                  inherit hostname;
                  attribute_name = name;
                  rekey_file = str (secrets.${{name}}.rekeyFile or "");
                  bitwarden = secrets.${{name}}.bitwarden;
                }}) withBitwarden;

              # Master identities are the same on every host; take them from
              # the first one we evaluate anyway, so no extra host is forced.
              identityHost = builtins.head (hosts ++ builtins.attrNames flake.nixosConfigurations);
              masterIdentities =
                flake.nixosConfigurations.${{identityHost}}.config.age.rekey.masterIdentities or [];
            in {{
              out_path = str flake.outPath;
              master_identities = map (id: str (id.identity or id)) masterIdentities;
              secrets = builtins.concatLists (map getHostSecrets hosts);
            }}
            "#,
            flake = flake_ref,
            hosts = hosts_expr,
        );

        let output = Command::new("nix")
            .args(["eval", "--json", "--impure", "--expr", &nix_expr])
            .output()
            .context("Failed to run nix eval")?;

        if !output.status.success() {
            let error = String::from_utf8_lossy(&output.stderr);
            return Err(anyhow::anyhow!("Failed to evaluate secrets: {}", error));
        }

        let raw: RawEvaluation =
            serde_json::from_slice(&output.stdout).context("Failed to parse nix eval output")?;

        let mut secrets = Vec::new();
        for s in raw.secrets {
            match serde_json::from_value::<BitwardenConfig>(s.bitwarden) {
                Ok(bitwarden) => {
                    let rekey_file = self.to_worktree_path(&raw.out_path, &s.rekey_file);
                    secrets.push(AgeSecret {
                        hostname: s.hostname,
                        attribute_name: s.attribute_name,
                        rekey_file,
                        bitwarden,
                    })
                }
                Err(e) => warn!(
                    "Ignoring {}/{}: bad bitwarden config: {}",
                    s.hostname, s.attribute_name, e
                ),
            }
        }

        let master_identities = raw
            .master_identities
            .iter()
            .filter_map(|p| {
                let mapped = self.to_worktree_path(&raw.out_path, p);
                if Path::new(&mapped).exists() {
                    return Some(mapped);
                }
                // Identities living outside the flake source: fall back to the
                // conventional location by file name.
                let name = Path::new(p).file_name()?.to_string_lossy().to_string();
                let guess = format!("{}/secrets/masterKeys/{}", self.flake_path, name);
                if Path::new(&guess).exists() {
                    Some(guess)
                } else {
                    warn!("Master identity not found in the working tree: {}", p);
                    None
                }
            })
            .collect::<Vec<_>>();

        info!(
            "Found {} secrets with bitwarden config, {} master identities",
            secrets.len(),
            master_identities.len()
        );
        Ok(Evaluation { secrets, master_identities })
    }

    /// Map a path inside the flake's store copy back to the working tree, so we
    /// read (and checksum) the master-encrypted file the human just edited.
    fn to_worktree_path(&self, out_path: &str, path: &str) -> String {
        let prefix = format!("{}/", out_path);
        match path.strip_prefix(&prefix) {
            Some(rel) => format!("{}/{}", self.flake_path, rel),
            None => path.to_string(),
        }
    }

    /// The master-encrypted source file for a secret. Pure filesystem work; the
    /// path was already resolved by `evaluate`.
    pub fn resolve_age_file_path(&self, secret: &AgeSecret) -> Result<String> {
        if secret.rekey_file.is_empty() {
            return Err(anyhow::anyhow!("No rekeyFile specified for {}", secret.attribute_name));
        }
        if Path::new(&secret.rekey_file).exists() {
            debug!("Found age file at: {}", secret.rekey_file);
            return Ok(secret.rekey_file.clone());
        }
        Err(anyhow::anyhow!(
            "Master-encrypted file for '{}' not found at {}",
            secret.attribute_name,
            secret.rekey_file
        ))
    }
}
