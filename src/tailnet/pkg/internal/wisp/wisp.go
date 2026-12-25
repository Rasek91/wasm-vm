package wisp

import (
	"encoding/binary"
)

func Header(packetType PacketType, streamID uint32, payloadLength int) (packet []byte) {
	packet = make([]byte, HeaderLength, HeaderLength+payloadLength)
	packet[0] = byte(packetType)
	binary.LittleEndian.PutUint32(packet[1:], streamID)
	return
}

func Data(streamID uint32, data []byte) (packet []byte) {
	packet = append(Header(DataPacketType, streamID, len(data)), data...)
	return
}

func Continue(streamID uint32, remaining uint32) (packet []byte) {
	packet = binary.LittleEndian.AppendUint32(Header(ContinuePacketType, streamID, 4), remaining)
	return
}

func Credit(streamID uint32, bytes uint32) (packet []byte) {
	packet = binary.LittleEndian.AppendUint32(Header(CreditPacketType, streamID, 4), bytes)
	return
}

func Close(streamID uint32, reason CloseReason) (packet []byte) {
	packet = append(Header(ClosePacketType, streamID, 1), byte(reason))
	return
}

func Shutdown(streamID uint32) (packet []byte) {
	packet = Header(ShutdownPacketType, streamID, 0)
	return
}

func Connect(streamID uint32, streamType StreamType, host string, port uint16) (packet []byte) {
	packet = append(Header(ConnectPacketType, streamID, 3+len(host)), byte(streamType))
	packet = binary.LittleEndian.AppendUint16(packet, port)
	packet = append(packet, host...)
	return
}

// Listen asks for the connections that come in on a port.
func Listen(port uint16) (packet []byte) {
	packet = binary.LittleEndian.AppendUint16(Header(ListenPacketType, 0, 2), port)
	return
}

// Listening answers Listen: Listens and where others reach the port, or why the client doesn't get it.
func Listening(port uint16, reason CloseReason, where string) (packet []byte) {
	packet = binary.LittleEndian.AppendUint16(Header(ListeningPacketType, 0, 3+len(where)), port)
	packet = append(append(packet, byte(reason)), where...)
	return
}

// Accept opens the stream of a connection that `from` made to a port.
func Accept(streamID uint32, port uint16, window uint32, from string) (packet []byte) {
	packet = binary.LittleEndian.AppendUint16(Header(AcceptPacketType, streamID, 6+len(from)), port)
	packet = append(binary.LittleEndian.AppendUint32(packet, window), from...)
	return
}

// Info is a v2 INFO packet on stream 0 with these extension records.
func Info(extensions []Extension) (packet []byte) {
	packet = append(Header(InfoPacketType, 0, 2), 2, 0)
	for _, extension := range extensions {
		packet = append(packet, byte(extension.ID))
		packet = binary.LittleEndian.AppendUint32(packet, uint32(len(extension.Payload)))
		packet = append(packet, extension.Payload...)
	}
	return
}

// Decode reads one packet. Bytes after a fixed-size payload are ignored, as in frame.zig.
func Decode(bytes []byte) (packet Packet, err error) {
	if len(bytes) < HeaderLength {
		err = ErrTruncated
		return
	}
	packet.Type = PacketType(bytes[0])
	packet.StreamID = binary.LittleEndian.Uint32(bytes[1:])
	body := bytes[HeaderLength:]
	switch packet.Type {
	case ConnectPacketType:
		if len(body) < 3 {
			err = ErrTruncated
			return
		}
		packet.StreamType = StreamType(body[0])
		packet.Port = binary.LittleEndian.Uint16(body[1:])
		packet.Host = string(body[3:])
	case DataPacketType:
		packet.Data = body
	case
		ContinuePacketType,
		CreditPacketType:
		if len(body) < 4 {
			err = ErrTruncated
			return
		}
		packet.Value = binary.LittleEndian.Uint32(body)
	case ClosePacketType:
		if len(body) < 1 {
			err = ErrTruncated
			return
		}
		packet.Reason = CloseReason(body[0])
	case InfoPacketType:
		if len(body) < 2 {
			err = ErrTruncated
			return
		}
		packet.Major, packet.Minor = body[0], body[1]
		packet.Data = body[2:]
	case ShutdownPacketType:
	case ListenPacketType:
		if len(body) < 2 {
			err = ErrTruncated
			return
		}
		packet.Port = binary.LittleEndian.Uint16(body)
	case ListeningPacketType:
		if len(body) < 3 {
			err = ErrTruncated
			return
		}
		packet.Port, packet.Reason, packet.Text = binary.LittleEndian.Uint16(body), CloseReason(body[2]), string(body[3:])
	case AcceptPacketType:
		if len(body) < 6 {
			err = ErrTruncated
			return
		}
		packet.Port, packet.Value, packet.Text = binary.LittleEndian.Uint16(body), binary.LittleEndian.Uint32(body[2:]), string(body[6:])
	default:
		// HOP_LIMIT, CONNECT_HOP_LIMIT and ICMP_ERROR belong to extensions this server doesn't offer
		err = ErrUnknownType
		return
	}
	return
}

// Extensions splits an INFO packet's records: an id byte, a little-endian u32 length and that
// many bytes each.
func Extensions(records []byte) (extensions []Extension, err error) {
	for len(records) > 0 {
		if len(records) < 5 {
			err = ErrTruncated
			return
		}
		length := binary.LittleEndian.Uint32(records[1:])
		if uint64(length) > uint64(len(records)-5) {
			err = ErrTruncated
			return
		}
		extensions = append(extensions, Extension{ID: ExtensionID(records[0]), Payload: records[5 : 5+length]})
		records = records[5+length:]
	}
	return
}
