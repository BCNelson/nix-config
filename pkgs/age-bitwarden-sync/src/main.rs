mod bitwarden;
mod models;
mod nix_eval;
mod sync;

use anyhow::Result;
use clap::Parser;
use std::env;
use std::path::PathBuf;
use tracing::{error, info};
use tracing_subscriber;

#[derive(Parser, Debug)]
#[clap(author, version, about = "Sync age-encrypted secrets to Bitwarden")]
struct Args {
    /// Path to the flake (defaults to current directory)
    #[clap(short, long, default_value = ".")]
    flake: String,

    /// Path to age identity file (optional when using FIDO keys)
    #[clap(short, long)]
    identity: Option<PathBuf>,
    
    /// Use FIDO key for decryption (no identity file needed)
    #[clap(short = 'f', long)]
    fido: bool,

    /// Bitwarden password (can also use BW_PASSWORD env var)
    #[clap(short = 'p', long, env = "BW_PASSWORD")]
    password: Option<String>,

    /// Only sync secrets from specific host(s) (can be specified multiple times)
    #[clap(short = 'H', long = "host")]
    hosts: Vec<String>,

    /// Verbose output
    #[clap(short, long)]
    verbose: bool,
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();

    // Setup logging
    let filter = if args.verbose {
        "age_bitwarden_sync=debug,info"
    } else {
        "age_bitwarden_sync=info"
    };
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .init();

    info!("Starting age-bitwarden-sync");

    // Identities. With --fido they are the master identities declared in the
    // flake, which the syncer reads out of its single evaluation (evaluating
    // here too would pay the flake copy twice).
    let age_identities = if args.fido {
        info!("Using FIDO key for decryption (master identities come from the flake)");
        vec![]
    } else if let Some(path) = args.identity {
        info!("Using age identity: {}", path.display());
        vec![path.to_string_lossy().to_string()]
    } else {
        let home = env::var("HOME").unwrap_or_else(|_| ".".to_string());
        let found = [
            PathBuf::from(&home).join(".config/age/keys.txt"),
            PathBuf::from(&home).join(".age/keys.txt"),
            PathBuf::from("./secrets/keys.txt"),
        ]
        .into_iter()
        .find(|p| p.exists());
        match found {
            Some(path) => {
                info!("Found age identity at: {}", path.display());
                vec![path.to_string_lossy().to_string()]
            }
            None => {
                return Err(anyhow::anyhow!(
                    "No age identity found. Please provide one with -i or use --fido for FIDO keys"
                ))
            }
        }
    };

    if let Some(password) = args.password {
        env::set_var("BW_PASSWORD", password);
    }

    let mut syncer =
        sync::SecretSyncer::new(args.flake, args.fido, age_identities, args.hosts).await?;

    match syncer.sync_all().await {
        Ok(_) => {
            info!("Sync completed successfully!");
            Ok(())
        }
        Err(e) => {
            error!("Sync failed: {}", e);
            std::process::exit(1);
        }
    }
}
