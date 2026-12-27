use std::{ptr::null_mut, time::{Duration, Instant}};

use idevice::{IdeviceError, ReadWrite, RsdService, dvt::{message::AuxValue, remote_server::{Channel, RemoteServerClient}}};
use plist::Value;

use super::remote_server::RemoteServerHandle;
use crate::{IdeviceFfiError, core_device_proxy::AdapterHandle, rsd::RsdHandshakeHandle,
            ffi_err, run_sync, run_sync_local};

#[path = "frame_rate.rs"]
mod frame_rate;
use frame_rate::FrameRate;

#[path = "monitor_extras.rs"]
mod monitor_extras;

const GRAPHICS: &str = "com.apple.instruments.server.services.graphics.opengl";
const GPU_COUNTERS: &str = "com.apple.instruments.server.services.gpu";
const FRAME_TRACE: &str = "com.apple.instruments.server.services.coreprofilesessiontap";
const RPC_TIMEOUT: Duration = Duration::from_secs(5);

pub struct GpuGraphics(Channel<'static, Box<dyn ReadWrite>>);

pub struct GpuFrameTrace {
    channel: Channel<'static, Box<dyn ReadWrite>>,
    rate: FrameRate,
    latest: Option<(Instant, f64)>,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_dvt_connect(
    adapter: *mut AdapterHandle,
    handshake: *mut RsdHandshakeHandle,
    out: *mut *mut RemoteServerHandle,
) -> *mut IdeviceFfiError {
    let adapter = unsafe { &mut (*adapter).0 };
    let handshake = unsafe { &mut (*handshake).0 };
    let result = run_sync_local(async {
        tokio::time::timeout(RPC_TIMEOUT, async {
            let mut server = RemoteServerClient::connect_rsd(adapter, handshake).await?;
            server.read_message(0).await?;
            Ok::<_, IdeviceError>(server)
        }).await.map_err(|_| IdeviceError::Timeout)?
    });
    match result {
        Ok(server) => {
            unsafe { *out = Box::into_raw(Box::new(RemoteServerHandle(server))); }
            null_mut()
        }
        Err(error) => ffi_err!(error),
    }
}

fn output_plist(value: &Value, bytes: *mut *mut u8, len: *mut usize) -> *mut IdeviceFfiError {
    let mut buf = Vec::new();
    if let Err(error) = value.to_writer_binary(&mut buf) {
        return ffi_err!(IdeviceError::InternalError(error.to_string()));
    }
    let mut buf = buf.into_boxed_slice();
    unsafe {
        *len = buf.len();
        *bytes = buf.as_mut_ptr();
    }
    std::mem::forget(buf);
    null_mut()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_graphics_open(
    server: *mut RemoteServerHandle,
    out: *mut *mut GpuGraphics,
) -> *mut IdeviceFfiError {
    let server = unsafe { &mut (*server).0 };
    let result = run_sync(async move {
        tokio::time::timeout(RPC_TIMEOUT, async {
            let mut channel = server.make_channel(GRAPHICS).await?;
            channel.call_method(
                Some(Value::String("startSamplingAtTimeInterval:".into())),
                Some(vec![AuxValue::Double(0.0)]),
                true,
            ).await?;
            channel.read_message().await?;
            Ok::<_, IdeviceError>(channel)
        }).await.map_err(|_| IdeviceError::Timeout)?
    });
    match result {
        Ok(channel) => {
            unsafe { *out = Box::into_raw(Box::new(GpuGraphics(channel))); }
            null_mut()
        }
        Err(error) => ffi_err!(error),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_graphics_next(
    graphics: *mut GpuGraphics,
    bytes: *mut *mut u8,
    len: *mut usize,
) -> *mut IdeviceFfiError {
    let channel = unsafe { &mut (*graphics).0 };
    let result = run_sync(async move {
        tokio::time::timeout(RPC_TIMEOUT, async {
            loop {
                let message = channel.read_message().await?;
                if let Some(Value::Dictionary(data)) = message.data {
                    if data.contains_key("XRVideoCardRunTimeStamp") {
                        return Ok::<_, IdeviceError>(Value::Dictionary(data));
                    }
                }
            }
        }).await.map_err(|_| IdeviceError::Timeout)?
    });
    match result {
        Ok(data) => output_plist(&data, bytes, len),
        Err(error) => ffi_err!(error),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_graphics_close(graphics: *mut GpuGraphics, graceful: bool) {
    if graphics.is_null() { return; }
    let mut graphics = unsafe { Box::from_raw(graphics) };
    if graceful {
        let _ = run_sync(async move {
            tokio::time::timeout(RPC_TIMEOUT, graphics.0.call_method(
                Some(Value::String("stopSampling".into())), None, false,
            )).await
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_counter_info(
    server: *mut RemoteServerHandle,
    bytes: *mut *mut u8,
    len: *mut usize,
) -> *mut IdeviceFfiError {
    let server = unsafe { &mut (*server).0 };
    let result = run_sync(async move {
        tokio::time::timeout(RPC_TIMEOUT, async {
            let mut channel = server.make_channel(GPU_COUNTERS).await?;
            channel.call_method(Some(Value::String("requestDeviceGPUInfo".into())), None, true).await?;
            let data = channel.read_message().await?.data;
            data.ok_or_else(|| IdeviceError::UnexpectedResponse("missing GPU capability reply".into()))
        }).await.map_err(|_| IdeviceError::Timeout)?
    });
    match result {
        Ok(data) => output_plist(&data, bytes, len),
        Err(error) => ffi_err!(error),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_frame_open(
    server: *mut RemoteServerHandle,
    config: *const u8,
    size: usize,
    seconds_per_tick: f64,
    out: *mut *mut GpuFrameTrace,
) -> *mut IdeviceFfiError {
    let config = unsafe { std::slice::from_raw_parts(config, size) }.to_vec();
    let server = unsafe { &mut (*server).0 };
    let result = run_sync(async move {
        tokio::time::timeout(RPC_TIMEOUT, async {
            let mut channel = server.make_channel(FRAME_TRACE).await?;
            channel.call_method(Some("setConfig:"), Some(vec![AuxValue::Array(config)]), false).await?;
            channel.call_method(Some("start"), None, false).await?;
            Ok::<_, IdeviceError>(channel)
        }).await.map_err(|_| IdeviceError::Timeout)?
    });
    match result {
        Ok(channel) => {
            let trace = GpuFrameTrace { channel, rate: FrameRate::new(seconds_per_tick), latest: None };
            unsafe { *out = Box::into_raw(Box::new(trace)); }
            null_mut()
        }
        Err(error) => ffi_err!(error),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_frame_poll(
    trace: *mut GpuFrameTrace,
    out: *mut f64,
) -> *mut IdeviceFfiError {
    let trace = unsafe { &mut *trace };
    let result = run_sync(async move {
        for _ in 0..32 {
            let next = tokio::time::timeout(Duration::from_millis(25), trace.channel.read_message()).await;
            let Ok(next) = next else { break; };
            let message = next?;
            if message.data.as_ref().and_then(Value::as_dictionary)
                .and_then(|d| d.get("status")).and_then(Value::as_signed_integer)
                .is_some_and(|status| status != 0)
            {
                return Err(IdeviceError::UnexpectedResponse("frame trace rejected".into()));
            }
            let payload = match message.data {
                Some(Value::Data(bytes)) => Some(bytes),
                _ => message.raw_data,
            };
            if let Some(raw) = payload {
                if let Some(rate) = trace.rate.ingest(&raw) {
                    trace.latest = Some((Instant::now(), rate));
                }
            }
        }
        Ok::<_, IdeviceError>(trace.latest.filter(|(time, _)| time.elapsed() < Duration::from_secs(2))
            .map(|(_, rate)| rate).unwrap_or(f64::NAN))
    });
    match result {
        Ok(rate) => {
            unsafe { *out = rate; }
            null_mut()
        }
        Err(error) => ffi_err!(error),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpu_frame_close(trace: *mut GpuFrameTrace) {
    if trace.is_null() { return; }
    let mut trace = unsafe { Box::from_raw(trace) };
    let _ = run_sync(async move {
        tokio::time::timeout(RPC_TIMEOUT, trace.channel.call_method(Some("stop"), None, false)).await
    });
}
