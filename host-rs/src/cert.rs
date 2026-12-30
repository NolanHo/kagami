// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Persistent ECDSA P-256 TLS identity generation and SHA-256 fingerprint loading.

use anyhow::{Context, Result};
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, SanType};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use sha2::{Digest, Sha256};
use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use time::{Duration, OffsetDateTime};

pub struct HostIdentity {
    pub cert_der: CertificateDer<'static>,
    pub key_der: PrivateKeyDer<'static>,
    pub sha256_fingerprint: String,
    #[allow(dead_code)]
    pub cert_path: PathBuf,
}

pub fn load_or_generate(config_dir: &Path, extra_ips: &[IpAddr]) -> Result<HostIdentity> {
    fs::create_dir_all(config_dir)?;
    let cert_path = config_dir.join("cert.der");
    let key_path = config_dir.join("key.der");

    let (cert_bytes, key_bytes) = if cert_path.exists() && key_path.exists() {
        (
            fs::read(&cert_path).context("read cert.der")?,
            fs::read(&key_path).context("read key.der")?,
        )
    } else {
        let mut params = CertificateParams::default();
        let mut dn = DistinguishedName::new();
        dn.push(DnType::CommonName, "kagami-host");
        params.distinguished_name = dn;

        let now = OffsetDateTime::now_utc();
        params.not_before = now - Duration::days(1);
        params.not_after = now + Duration::days(365);

        params.subject_alt_names = vec![
            SanType::DnsName("localhost".try_into()?),
            SanType::DnsName("kagami.local".try_into()?),
            SanType::IpAddress(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)),
        ];
        for ip in extra_ips {
            params.subject_alt_names.push(SanType::IpAddress(*ip));
        }

        let key_pair = KeyPair::generate()?;
        let cert = params.self_signed(&key_pair)?;
        let cert_bytes = cert.der().to_vec();
        let key_bytes = key_pair.serialize_der();

        fs::write(&cert_path, &cert_bytes).context("write cert.der")?;
        fs::write(&key_path, &key_bytes).context("write key.der")?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600));
        }

        (cert_bytes, key_bytes)
    };

    let digest = Sha256::digest(&cert_bytes);
    let sha256_fingerprint = digest
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":");

    Ok(HostIdentity {
        cert_der: CertificateDer::from(cert_bytes),
        key_der: PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_bytes)),
        sha256_fingerprint,
        cert_path,
    })
}
