#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_tunnel_connect(
    port: u16,
    pairing: *mut RpPairingFileHandle,
    adapter: *mut *mut AdapterHandle,
    handshake: *mut *mut RsdHandshakeHandle,
) -> *mut IdeviceFfiError {
    let address = std::net::SocketAddr::from(([10, 7, 0, 1], port));
    let pairing = unsafe { &mut (*pairing).0 };
    let result = run_sync_local(async {
        tokio::time::timeout(std::time::Duration::from_secs(12), async {
            let stream = tokio::net::TcpStream::connect(address).await?;
            let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), "iPad GPU Probe");
            client.attempt_pair_verify().await?;
            client.validate_pairing(pairing).await?;
            finish_tunnel(&mut client, address).await
        }).await.map_err(|_| IdeviceError::Timeout)?
    });
    match result {
        Ok((provider, rsd)) => {
            write_result(provider, rsd, adapter, handshake);
            null_mut()
        }
        Err(error) => ffi_err!(error),
    }
}
