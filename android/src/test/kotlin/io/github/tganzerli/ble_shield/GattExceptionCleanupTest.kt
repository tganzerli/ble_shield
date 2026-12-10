package io.github.tganzerli.ble_shield

import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattService
import android.os.Handler
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import org.mockito.Mockito

/*
 * A pending future is registered before its GATT call, so a reply arriving
 * before the call returns finds it. When the call throws instead (Android 13+
 * throws IllegalArgumentException for a value over 512 bytes), the future must
 * leave the list: otherwise the next operation's callback completes it and the
 * next operation times out (found on a device bench).
 */
internal class GattExceptionCleanupTest {
    private val deviceAddress = "AA:BB:CC:DD:EE:FF"
    private val serviceUuid = UUID.fromString("0000fff0-0000-1000-8000-00805f9b34fb")
    private val charUuid = UUID.fromString("0000fff1-0000-1000-8000-00805f9b34fb")
    private val descUuid = UUID.fromString("00002901-0000-1000-8000-00805f9b34fb")

    private val service = Mockito.mock(BluetoothGattService::class.java)
    private val characteristic = Mockito.mock(BluetoothGattCharacteristic::class.java)
    private val descriptor = Mockito.mock(BluetoothGattDescriptor::class.java)
    private val gatt = Mockito.mock(BluetoothGatt::class.java)

    init {
        val device = Mockito.mock(BluetoothDevice::class.java)
        Mockito.`when`(device.address).thenReturn(deviceAddress)
        Mockito.`when`(service.uuid).thenReturn(serviceUuid)
        Mockito.`when`(service.characteristics).thenReturn(listOf(characteristic))
        Mockito.`when`(service.getCharacteristic(charUuid)).thenReturn(characteristic)
        Mockito.`when`(characteristic.uuid).thenReturn(charUuid)
        Mockito.`when`(characteristic.service).thenReturn(service)
        Mockito.`when`(characteristic.properties).thenReturn(
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE
        )
        Mockito.`when`(characteristic.descriptors).thenReturn(listOf(descriptor))
        Mockito.`when`(characteristic.getDescriptor(descUuid)).thenReturn(descriptor)
        Mockito.`when`(descriptor.uuid).thenReturn(descUuid)
        Mockito.`when`(descriptor.characteristic).thenReturn(characteristic)
        Mockito.`when`(gatt.device).thenReturn(device)
        Mockito.`when`(gatt.services).thenReturn(listOf(service))
        Mockito.`when`(gatt.getService(serviceUuid)).thenReturn(service)
    }

    private fun plugin(): BleShieldPlugin {
        val plugin = BleShieldPlugin()
        // Completions are posted to the main looper; run them inline.
        val handler = Mockito.mock(Handler::class.java)
        Mockito.doAnswer { invocation ->
            invocation.getArgument<Runnable>(0).run()
            true
        }.`when`(handler).post(Mockito.any())
        plugin.setField("mainThreadHandler", handler)
        plugin.gattRegistry().put(gatt)
        return plugin
    }

    private fun code(result: Result<*>): String? = (result.exceptionOrNull() as FlutterError).code

    private fun BleShieldPlugin.write(value: ByteArray, onResult: (Result<Unit>) -> Unit) =
        writeValue(
            deviceAddress,
            serviceUuid.toString(),
            charUuid.toString(),
            value,
            BleOutputProperty.WITH_RESPONSE,
            null,
            null,
            onResult,
        )

    @Test
    fun aThrowingWriteLeavesNoFutureAndTheNextWriteCompletes() {
        val plugin = plugin()
        val pending = plugin.getField<MutableList<WriteResultFuture>>("writeResultFutureList")
        @Suppress("DEPRECATION")
        Mockito.`when`(gatt.writeCharacteristic(characteristic))
            .thenThrow(IllegalArgumentException("value should not be longer than max length of an attribute value"))
        val first = mutableListOf<Result<Unit>>()

        plugin.write(ByteArray(514)) { first.add(it) }

        assertEquals(BleShieldNativeErrorCode.ILLEGAL_ARGUMENT.raw.toString(), code(first.single()))
        assertTrue(pending.isEmpty(), "the failed write left its future behind")

        // doReturn: `when` would call the stub that throws.
        @Suppress("DEPRECATION")
        Mockito.doReturn(true).`when`(gatt).writeCharacteristic(characteristic)
        val second = mutableListOf<Result<Unit>>()
        plugin.write(ByteArray(512)) { second.add(it) }
        plugin.onCharacteristicWrite(gatt, characteristic, BluetoothGatt.GATT_SUCCESS)

        assertTrue(second.single().isSuccess)
        assertEquals(1, first.size, "the reply of the second write is not the first's")
    }

    @Test
    fun aThrowingDescriptorWriteLeavesNoFuture() {
        val plugin = plugin()
        val pending = plugin.getField<MutableList<WriteDescriptorResultFuture>>("writeDescriptorResultFutureList")
        @Suppress("DEPRECATION")
        Mockito.`when`(gatt.writeDescriptor(descriptor)).thenThrow(IllegalArgumentException("too long"))
        val results = mutableListOf<Result<Unit>>()

        plugin.writeDescriptorValue(
            deviceAddress,
            serviceUuid.toString(),
            charUuid.toString(),
            descUuid.toString(),
            ByteArray(514),
            null,
            null,
            null,
        ) { results.add(it) }

        assertEquals(BleShieldNativeErrorCode.ILLEGAL_ARGUMENT.raw.toString(), code(results.single()))
        assertTrue(pending.isEmpty())
    }

    @Test
    fun aDescriptorReplyBeforeTheReadReturnsCompletesIt() {
        val plugin = plugin()
        Mockito.`when`(gatt.readDescriptor(descriptor)).thenAnswer {
            plugin.onDescriptorRead(gatt, descriptor, BluetoothGatt.GATT_SUCCESS, byteArrayOf(7))
            true
        }
        val reads = mutableListOf<Result<ByteArray>>()

        plugin.readDescriptorValue(
            deviceAddress,
            serviceUuid.toString(),
            charUuid.toString(),
            descUuid.toString(),
            null,
            null,
            null,
        ) { reads.add(it) }

        assertEquals(7.toByte(), reads.single().getOrThrow().single())
    }

    @Test
    fun aDescriptorReadThatDoesNotStartLeavesNoFuture() {
        val plugin = plugin()
        val pending = plugin.getField<MutableList<ReadDescriptorResultFuture>>("readDescriptorResultFutureList")
        Mockito.`when`(gatt.readDescriptor(descriptor)).thenReturn(false)
        val reads = mutableListOf<Result<ByteArray>>()

        plugin.readDescriptorValue(
            deviceAddress,
            serviceUuid.toString(),
            charUuid.toString(),
            descUuid.toString(),
            null,
            null,
            null,
        ) { reads.add(it) }

        assertEquals(BleShieldNativeErrorCode.READ_FAILED.raw.toString(), code(reads.single()))
        assertTrue(pending.isEmpty())
    }

    @Test
    fun anRssiReplyBeforeTheReadReturnsCompletesIt() {
        val plugin = plugin()
        Mockito.`when`(gatt.readRemoteRssi()).thenAnswer {
            plugin.onReadRemoteRssi(gatt, -42, BluetoothGatt.GATT_SUCCESS)
            true
        }
        val reads = mutableListOf<Result<Long>>()

        plugin.readRssi(deviceAddress) { reads.add(it) }

        assertEquals(-42L, reads.single().getOrThrow())
    }

    @Test
    fun anRssiReadThatDoesNotStartLeavesNoFuture() {
        val plugin = plugin()
        val pending = plugin.getField<MutableList<RssiResultFuture>>("rssiResultFutureList")
        Mockito.`when`(gatt.readRemoteRssi()).thenReturn(false)
        val reads = mutableListOf<Result<Long>>()

        plugin.readRssi(deviceAddress) { reads.add(it) }

        assertTrue(reads.single().isFailure)
        assertTrue(pending.isEmpty())
    }
}
