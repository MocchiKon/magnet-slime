package dev.slimevr.udp

import kotlinx.io.Buffer
import kotlin.test.Test
import kotlin.test.assertEquals

class RawMagnetometerPacketTest {
	@Test
	fun readsSlimeMotionTrackerRawMagnetometer() {
		// sensor 1, x = 107, y = -806, z = -1811, big-endian int16 as the ESP firmware writes them
		val payload = Buffer().apply {
			writeByte(1)
			writeShort(107)
			writeShort(-806)
			writeShort(-1811)
		}
		assertEquals(PacketType.RAW_MAGNETOMETER, PacketType.fromId(210))
		assertEquals(RawMagnetometer(sensorId = 1, x = 107, y = -806, z = -1811), readPacket(PacketType.RAW_MAGNETOMETER, payload))
	}

	@Test
	fun readsRawMagnetometerInsideACompactBundle() {
		val inner = Buffer().apply {
			writeByte(210.toByte())
			writeByte(0)
			writeShort(1)
			writeShort(2)
			writeShort(3)
		}
		val bundle = Buffer().apply {
			writeByte(inner.size.toByte())
			write(inner, inner.size)
		}
		val packets = PacketBundleCompact.read(bundle).packets
		assertEquals(listOf<UDPPacket>(RawMagnetometer(0, 1, 2, 3)), packets)
	}
}
