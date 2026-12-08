//! Server-sent events, as `ServerSentEventDecoder` in Sources/Sayzen/Providers.swift reads them.

use super::client::ChatError;

const LIMIT: usize = 4 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Event {
    pub name: String,
    pub data: String,
}

/// Accepts arbitrary byte fragments, including a split UTF-8 character or CRLF.
#[derive(Default)]
pub struct Decoder {
    buffer: Vec<u8>,
    name: Option<String>,
    data: Vec<String>,
    data_bytes: usize,
}

impl Decoder {
    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<Event>, ChatError> {
        self.buffer.extend_from_slice(bytes);
        if self.buffer.len() > LIMIT { return Err(ChatError::InvalidResponse); }
        let mut events = Vec::new();
        while let Some(newline) = self.buffer.iter().position(|&byte| byte == b'\n') {
            let line: Vec<u8> = self.buffer.drain(..=newline).take(newline).collect();
            if let Some(event) = self.consume(Self::line(&line)?)? { events.push(event); }
        }
        Ok(events)
    }

    pub fn finish(&mut self) -> Result<Vec<Event>, ChatError> {
        let mut events = Vec::new();
        if !self.buffer.is_empty() {
            let line = std::mem::take(&mut self.buffer);
            if let Some(event) = self.consume(Self::line(&line)?)? { events.push(event); }
        }
        if let Some(event) = self.consume(String::new())? { events.push(event); }
        Ok(events)
    }

    fn line(bytes: &[u8]) -> Result<String, ChatError> {
        let mut line = String::from_utf8(bytes.to_vec()).map_err(|_| ChatError::InvalidResponse)?;
        if line.ends_with('\r') { line.pop(); }
        Ok(line)
    }

    fn consume(&mut self, line: String) -> Result<Option<Event>, ChatError> {
        if line.is_empty() {
            let name = self.name.take().unwrap_or_else(|| "message".into());
            let data = std::mem::take(&mut self.data);
            self.data_bytes = 0;
            return Ok((!data.is_empty()).then(|| Event { name, data: data.join("\n") }));
        }
        if line.starts_with(':') { return Ok(None); }
        let (field, value) = line.split_once(':').unwrap_or((line.as_str(), ""));
        let value = value.strip_prefix(' ').unwrap_or(value);
        match field {
            "event" => self.name = Some(value.to_owned()),
            "data" => {
                self.data_bytes += value.len();
                if self.data_bytes > LIMIT { return Err(ChatError::InvalidResponse); }
                self.data.push(value.to_owned());
            }
            _ => {}
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn events_survive_any_split_crlf_and_comments() {
        let text = ": ping\r\nevent: message_start\r\ndata: {\"a\":\"ğ\"}\r\n\r\ndata: one\ndata: two\n\n";
        let bytes = text.as_bytes();
        // Split inside the two-byte "ğ" and between \r and \n.
        for cut in 1..bytes.len() {
            let mut decoder = Decoder::default();
            let mut events = decoder.feed(&bytes[..cut]).unwrap();
            events.extend(decoder.feed(&bytes[cut..]).unwrap());
            events.extend(decoder.finish().unwrap());
            assert_eq!(events, vec![
                Event { name: "message_start".into(), data: "{\"a\":\"ğ\"}".into() },
                Event { name: "message".into(), data: "one\ntwo".into() },
            ], "cut at {cut}");
        }
    }

    #[test]
    fn a_last_event_without_a_blank_line_still_arrives() {
        let mut decoder = Decoder::default();
        assert!(decoder.feed(b"data: [DONE]").unwrap().is_empty());
        assert_eq!(decoder.finish().unwrap()[0].data, "[DONE]");
    }

    #[test]
    fn oversized_or_invalid_input_is_refused() {
        let mut decoder = Decoder::default();
        assert!(decoder.feed(&vec![b'a'; LIMIT + 1]).is_err());
        let mut decoder = Decoder::default();
        assert!(decoder.feed(b"data: \xff\n").is_err());
    }
}
