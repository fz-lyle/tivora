//! One active stream per AnyTLS session. A closed stream returns its TLS
//! connection to this handler only. Never replay application bytes on failure.
use super::*;
use futures::StreamExt;
use std::{sync::Mutex, time::Duration};
use tokio::{
    io::{ReadHalf, WriteHalf},
    sync::oneshot,
    time::{Instant, timeout},
};
use tokio_util::codec::{FramedRead, LengthDelimitedCodec};

const SYN_ACK: u8 = 7;
const HEART_REQUEST: u8 = 8;
const HEART_RESPONSE: u8 = 9;
const LIMIT: usize = 16;

type Checkout = oneshot::Sender<Wire>;
type Reader = FramedRead<ReadHalf<AnyStream>, LengthDelimitedCodec>;

struct Idle {
    since: Instant,
    checkout: oneshot::Sender<Checkout>,
}
pub(super) struct Pool {
    idle: Mutex<Vec<Idle>>,
    interval: Duration,
    timeout: Duration,
    minimum: usize,
}

impl Pool {
    pub fn new(
        interval: Option<u64>,
        ttl: Option<u64>,
        minimum: Option<u64>,
    ) -> Arc<Self> {
        Arc::new(Self {
            idle: Default::default(),
            interval: Duration::from_secs(interval.unwrap_or(30).max(1)),
            timeout: Duration::from_secs(ttl.unwrap_or(30).max(1)),
            minimum: minimum.unwrap_or(0).min(LIMIT as u64) as usize,
        })
    }

    fn park(self: &Arc<Self>, mut wire: Wire) {
        let (tx, mut rx) = oneshot::channel::<Checkout>();
        {
            let mut idle = self.idle.lock().unwrap();
            idle.retain(|entry| !entry.checkout.is_closed());
            if idle.len() == LIMIT {
                idle.remove(0);
            }
            idle.push(Idle {
                since: Instant::now(),
                checkout: tx,
            });
        }
        let pool = Arc::downgrade(self);
        let interval = self.interval;
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(interval);
            loop {
                tokio::select! {
                    request = &mut rx => {
                        if let Ok(reply) = request { let _ = reply.send(wire); }
                        return;
                    }
                    frame = wire.next() => match frame {
                        Ok((HEART_REQUEST, sid, _)) => {
                            if !matches!(timeout(Duration::from_secs(2), wire.pong(sid)).await, Ok(Ok(()))) { return; }
                        }
                        Err(_) | Ok((CMD_ALERT, _, _)) => return,
                        _ => {}
                    },
                    _ = tick.tick() => {
                        let Some(pool) = pool.upgrade() else { return };
                        let mut idle = pool.idle.lock().unwrap();
                        idle.retain(|entry| !entry.checkout.is_closed());
                        while idle.len() > pool.minimum && idle[0].since.elapsed() >= pool.timeout {
                            idle.remove(0);
                        }
                    }
                }
            }
        });
    }

    pub async fn resume(self: &Arc<Self>, sess: &Session) -> Option<AnyStream> {
        let entry = {
            let mut idle = self.idle.lock().unwrap();
            idle.retain(|entry| !entry.checkout.is_closed());
            idle.pop()?
        };
        let (tx, rx) = oneshot::channel();
        entry.checkout.send(tx).ok()?;
        let mut wire = rx.await.ok()?;
        // SYNACK validates the idle transport before exposing it to the caller.
        // On EOF, timeout or rejection, the caller can safely dial from scratch.
        match timeout(Duration::from_secs(2), wire.reopen(sess)).await {
            Ok(Ok(())) => Some(wire.relay(Some(self.clone()))),
            _ => None,
        }
    }
}

pub(super) struct Wire {
    reader: Reader,
    writer: WriteHalf<AnyStream>,
    sid: u32,
    acknowledged: bool,
}

impl Wire {
    pub fn new(stream: AnyStream) -> Self {
        let (read, writer) = tokio::io::split(stream);
        // FramedRead retains partial headers and bodies when a select branch
        // loses to local EOF or checkout.
        let reader = LengthDelimitedCodec::builder()
            .length_field_offset(5)
            .length_field_length(2)
            .length_adjustment(FRAME_HEADER_LEN as isize)
            .num_skip(0)
            .new_read(read);
        Self {
            reader,
            writer,
            sid: STREAM_ID,
            acknowledged: false,
        }
    }

    async fn next(&mut self) -> io::Result<(u8, u32, BytesMut)> {
        let frame = self
            .reader
            .next()
            .await
            .ok_or(io::ErrorKind::UnexpectedEof)??;
        Ok((
            frame[0],
            u32::from_be_bytes(frame[1..5].try_into().unwrap()),
            frame,
        ))
    }

    async fn pong(&mut self, sid: u32) -> io::Result<()> {
        Handler::write_frame(&mut self.writer, HEART_RESPONSE, sid, &[]).await?;
        self.writer.flush().await
    }

    async fn reopen(&mut self, sess: &Session) -> io::Result<()> {
        self.sid = self.sid.checked_add(1).ok_or(io::ErrorKind::InvalidData)?;
        let mut address = BytesMut::new();
        sess.destination.write_buf(&mut address);
        let mut request = Handler::encode_frame(CMD_SYN, self.sid, &[])?;
        request
            .extend_from_slice(&Handler::encode_frame(CMD_PSH, self.sid, &address)?);
        self.writer.write_all(&request).await?;
        self.writer.flush().await?;
        loop {
            let (cmd, sid, data) = self.next().await?;
            match cmd {
                HEART_REQUEST => self.pong(sid).await?,
                CMD_ALERT => return Err(io::ErrorKind::ConnectionAborted.into()),
                SYN_ACK if sid == self.sid && data.len() == FRAME_HEADER_LEN => {
                    return Ok(());
                }
                SYN_ACK | CMD_FIN | CMD_PSH if sid == self.sid => {
                    return Err(io::ErrorKind::ConnectionRefused.into());
                }
                _ => {}
            }
        }
    }

    pub fn relay(mut self, pool: Option<Arc<Pool>>) -> AnyStream {
        let (app, relay) = tokio::io::duplex(duplex_buffer_size());
        tokio::spawn(async move {
            match self.transfer(relay).await {
                Ok(()) if self.acknowledged => {
                    if let Some(pool) = pool {
                        pool.park(self);
                    }
                }
                Err(err) => debug!("AnyTLS stream ended: {err}"),
                _ => {}
            }
        });
        Box::new(app)
    }

    async fn transfer(&mut self, relay: tokio::io::DuplexStream) -> io::Result<()> {
        let started = Instant::now();
        let (mut input, mut output) = tokio::io::split(relay);
        let sid = self.sid;
        let (pong, mut hearts) = tokio::sync::mpsc::channel(4);
        let mut writing = false;
        let upload = async {
            let mut buf = vec![0u8; FRAME_HEADER_LEN + relay_buffer_size()];
            buf[0] = CMD_PSH;
            buf[1..5].copy_from_slice(&sid.to_be_bytes());
            loop {
                tokio::select! {
                    Some(id) = hearts.recv() => {
                        writing = true;
                        Handler::write_frame(&mut self.writer, HEART_RESPONSE, id, &[]).await?;
                    }
                    n = input.read(&mut buf[FRAME_HEADER_LEN..]) => {
                        let n = n?;
                        writing = true;
                        if n == 0 {
                            Handler::write_frame(&mut self.writer, CMD_FIN, sid, &[]).await?;
                            self.writer.flush().await?;
                            writing = false;
                            return Ok::<(), io::Error>(());
                        }
                        buf[5..7].copy_from_slice(&(n as u16).to_be_bytes());
                        self.writer.write_all(&buf[..FRAME_HEADER_LEN + n]).await?;
                    }
                }
                self.writer.flush().await?;
                writing = false;
            }
        };
        let download = async {
            let mut first = true;
            while let Some(frame) = self.reader.next().await {
                let frame = frame?;
                let id = u32::from_be_bytes(frame[1..5].try_into().unwrap());
                let data = &frame[FRAME_HEADER_LEN..];
                match frame[0] {
                    CMD_ALERT => return Err(io::ErrorKind::ConnectionAborted.into()),
                    HEART_REQUEST => {
                        pong.try_send(id).map_err(|_| io::ErrorKind::InvalidData)?
                    }
                    CMD_WASTE | CMD_SERVER_SETTINGS | CMD_UPDATE_PADDING_SCHEME => {}
                    SYN_ACK if id == sid => {
                        if !data.is_empty() {
                            return Err(io::ErrorKind::ConnectionRefused.into());
                        }
                        self.acknowledged = true;
                    }
                    CMD_PSH if id == sid => {
                        if first && !data.is_empty() {
                            tracing::info!(
                                first_payload_ms =
                                    started.elapsed().as_millis() as u64,
                                reused = sid != STREAM_ID,
                                "anytls first inbound payload"
                            );
                            first = false;
                        }
                        output.write_all(data).await?;
                    }
                    CMD_FIN if id == sid => return Ok(()),
                    _ => {}
                }
            }
            Err(io::ErrorKind::UnexpectedEof.into())
        };
        tokio::select! { res = upload => res, res = download => res }?;
        // A remote FIN can cancel a partial frame write. Discard that TLS session.
        if writing {
            return Err(io::ErrorKind::Interrupted.into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::SocksAddr;
    use tokio::io::duplex;

    fn target() -> Session {
        Session {
            destination: SocksAddr::try_from(("example.org".to_owned(), 443))
                .unwrap(),
            ..Default::default()
        }
    }

    #[tokio::test]
    async fn recycle_only_after_close_and_ignore_previous_stream_frames() {
        let pool = Pool::new(None, None, None);
        let (socket, mut peer) = duplex(4096);
        let mut app = Wire::new(Box::new(socket)).relay(Some(pool.clone()));
        Handler::write_frame(&mut peer, SYN_ACK, 1, &[])
            .await
            .unwrap();
        Handler::write_frame(&mut peer, CMD_PSH, 1, b"a")
            .await
            .unwrap();
        assert_eq!(app.read_u8().await.unwrap(), b'a');
        assert!(pool.resume(&target()).await.is_none());
        drop(app);
        let (cmd, id, _) = Handler::read_frame(&mut peer).await.unwrap();
        assert_eq!((cmd, id), (CMD_FIN, 1));
        Handler::write_frame(&mut peer, HEART_REQUEST, 0, &[])
            .await
            .unwrap();
        assert_eq!(
            Handler::read_frame(&mut peer).await.unwrap().0,
            HEART_RESPONSE
        );
        let server = async {
            let (cmd, id, _) = Handler::read_frame(&mut peer).await.unwrap();
            assert_eq!((cmd, id), (CMD_SYN, 2));
            assert_eq!(Handler::read_frame(&mut peer).await.unwrap().0, CMD_PSH);
            Handler::write_frame(&mut peer, SYN_ACK, 2, &[])
                .await
                .unwrap();
            Handler::write_frame(&mut peer, CMD_PSH, 1, b"old")
                .await
                .unwrap();
            Handler::write_frame(&mut peer, CMD_PSH, 2, b"new")
                .await
                .unwrap();
            Handler::write_frame(&mut peer, CMD_FIN, 2, &[])
                .await
                .unwrap();
        };
        let sess = target();
        let (stream, ()) = tokio::join!(pool.resume(&sess), server);
        let mut bytes = Vec::new();
        stream.unwrap().read_to_end(&mut bytes).await.unwrap();
        assert_eq!(bytes, b"new");
    }

    #[tokio::test]
    async fn stale_and_rejected_sessions_are_discarded() {
        let pool = Pool::new(None, None, None);
        let (socket, mut peer) = duplex(4096);
        pool.park(Wire::new(Box::new(socket)));
        let server = async {
            Handler::read_frame(&mut peer).await.unwrap();
            Handler::read_frame(&mut peer).await.unwrap();
            Handler::write_frame(&mut peer, SYN_ACK, 2, b"failed")
                .await
                .unwrap();
        };
        let sess = target();
        let (stream, ()) = tokio::join!(pool.resume(&sess), server);
        assert!(stream.is_none());
        let (socket, peer) = duplex(4096);
        pool.park(Wire::new(Box::new(socket)));
        drop(peer);
        assert!(pool.resume(&sess).await.is_none());
    }
}
