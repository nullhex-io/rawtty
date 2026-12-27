use rawtty_crypto::{
    build_standard_test_vectors, decrypt_alert, encrypt_alert, generate_device_keypair,
    PushAlertPayload,
};
use std::env;
use std::fs;
use std::process;
use std::time::{SystemTime, UNIX_EPOCH};

fn usage() -> ! {
    eprintln!(
        "Usage:
  rawtty-crypto keygen
  rawtty-crypto generate-vectors <output.json>
  rawtty-crypto encrypt --pubkey <b64url> --device-id <id> --terminal-id <tid> --title <title> --body <body> [--status <status>] [--ts <epoch>]
  rawtty-crypto decrypt --privkey <b64url> --device-id <id> --ct <b64url>"
    );
    process::exit(2);
}

fn arg_val(args: &[String], flag: &str) -> Option<String> {
    args.windows(2)
        .find(|w| w[0] == flag)
        .map(|w| w[1].clone())
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() < 2 {
        usage();
    }

    match args[1].as_str() {
        "keygen" => {
            let kp = generate_device_keypair();
            println!("{}", serde_json::to_string_pretty(&kp).unwrap());
        }
        "generate-vectors" => {
            let out = args.get(2).unwrap_or_else(|| usage());
            let vf = build_standard_test_vectors();
            if let Some(parent) = std::path::Path::new(out).parent() {
                fs::create_dir_all(parent).expect("create vector directory");
            }
            let json = serde_json::to_string_pretty(&vf).unwrap() + "\n";
            fs::write(out, json).expect("write test vectors");
            eprintln!("Wrote {} vectors to {out}", vf.vectors.len());
        }
        "encrypt" => {
            let pubkey = arg_val(&args, "--pubkey").unwrap_or_else(|| usage());
            let device_id = arg_val(&args, "--device-id").unwrap_or_else(|| usage());
            let terminal_id = arg_val(&args, "--terminal-id").unwrap_or_else(|| usage());
            let title = arg_val(&args, "--title").unwrap_or_else(|| "rawtty".into());
            let body = arg_val(&args, "--body").unwrap_or_else(|| usage());
            let status = arg_val(&args, "--status").unwrap_or_else(|| "blocked".into());
            let ts = arg_val(&args, "--ts")
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or_else(|| {
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_secs()
                });
            let payload = PushAlertPayload {
                v: 1,
                terminal_id,
                title,
                body,
                status,
                ts,
                host_id: None,
            };
            match encrypt_alert(&pubkey, &device_id, &payload) {
                Ok(ct) => println!("{ct}"),
                Err(e) => {
                    eprintln!("encrypt error: {e}");
                    process::exit(1);
                }
            }
        }
        "decrypt" => {
            let privkey = arg_val(&args, "--privkey").unwrap_or_else(|| usage());
            let device_id = arg_val(&args, "--device-id").unwrap_or_else(|| usage());
            let ct = arg_val(&args, "--ct").unwrap_or_else(|| usage());
            match decrypt_alert(&privkey, &device_id, &ct) {
                Ok(alert) => println!("{}", serde_json::to_string_pretty(&alert).unwrap()),
                Err(e) => {
                    eprintln!("decrypt error: {e}");
                    process::exit(1);
                }
            }
        }
        _ => usage(),
    }
}
