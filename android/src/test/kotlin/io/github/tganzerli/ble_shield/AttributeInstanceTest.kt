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
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue
import org.mockito.Mockito

/*
 * A device may repeat a UUID: two services, two characteristics of a service,
 * two descriptors of a characteristic.
 * The instance ids the discovery reports pick one of them, and a reply for one
 * must not complete the operation pending on the other.
 *
 * GATT used here: service S (instance 10) with characteristics C (instance 11,
 * descriptors D, D) and C (instance 12); service S (instance 20) with C
 * (instance 21).
 */
internal class AttributeInstanceTest {
    private val deviceAddress = "AA:BB:CC:DD:EE:FF"
    private val serviceUuid = UUID.fromString("a4d00001-0000-4000-8000-00000000a400")
    private val charUuid = UUID.fromString("a4d00002-0000-4000-8000-00000000a400")
    private val descUuid = UUID.fromString("00002901-0000-1000-8000-00805f9b34fb")

    private val mainLooper = mutableListOf<Runnable>()

    private val s1 = service(10)
    private val s2 = service(20)
    private val s1c1 = characteristic(s1, 11)
    private val s1c2 = characteristic(s1, 12)
    private val s2c1 = characteristic(s2, 21)
    private val d1 = descriptor(s1c1)
    private val d2 = descriptor(s1c1)

    init {
        Mockito.`when`(s1.characteristics).thenReturn(listOf(s1c1, s1c2))
        Mockito.`when`(s1.getCharacteristic(charUuid)).thenReturn(s1c1)
        Mockito.`when`(s2.characteristics).thenReturn(listOf(s2c1))
        Mockito.`when`(s2.getCharacteristic(charUuid)).thenReturn(s2c1)
        Mockito.`when`(s1c1.descriptors).thenReturn(listOf(d1, d2))
        Mockito.`when`(s1c1.getDescriptor(descUuid)).thenReturn(d1)
        Mockito.`when`(s1c2.descriptors).thenReturn(emptyList())
        Mockito.`when`(s2c1.descriptors).thenReturn(emptyList())
    }

    private fun service(instanceId: Int): BluetoothGattService {
        val service = Mockito.mock(BluetoothGattService::class.java)
        Mockito.`when`(service.uuid).thenReturn(serviceUuid)
        Mockito.`when`(service.instanceId).thenReturn(instanceId)
        return service
    }

    private fun characteristic(
        service: BluetoothGattService,
        instanceId: Int,
    ): BluetoothGattCharacteristic {
        val characteristic = Mockito.mock(BluetoothGattCharacteristic::class.java)
        Mockito.`when`(characteristic.uuid).thenReturn(charUuid)
        Mockito.`when`(characteristic.service).thenReturn(service)
        Mockito.`when`(characteristic.instanceId).thenReturn(instanceId)
        return characteristic
    }

    private fun descriptor(characteristic: BluetoothGattCharacteristic): BluetoothGattDescriptor {
        val descriptor = Mockito.mock(BluetoothGattDescriptor::class.java)
        Mockito.`when`(descriptor.uuid).thenReturn(descUuid)
        Mockito.`when`(descriptor.characteristic).thenReturn(characteristic)
        return descriptor
    }

    private fun gatt(): BluetoothGatt {
        val device = Mockito.mock(BluetoothDevice::class.java)
        Mockito.`when`(device.address).thenReturn(deviceAddress)
        val gatt = Mockito.mock(BluetoothGatt::class.java)
        Mockito.`when`(gatt.device).thenReturn(device)
        Mockito.`when`(gatt.services).thenReturn(listOf(s1, s2))
        Mockito.`when`(gatt.getService(serviceUuid)).thenReturn(s1)
        return gatt
    }

    private fun plugin(): BleShieldPlugin {
        val plugin = BleShieldPlugin()
        val handler = Mockito.mock(Handler::class.java)
        Mockito.doAnswer { invocation ->
            mainLooper.add(invocation.getArgument(0))
            true
        }.`when`(handler).post(Mockito.any())
        plugin.setField("mainThreadHandler", handler)
        return plugin
    }

    private fun drainMainLooper() {
        while (mainLooper.isNotEmpty()) {
            mainLooper.removeAt(0).run()
        }
    }

    @Test
    fun resolverPicksTheInstance() {
        val gatt = gatt()
        val s = serviceUuid.toString()
        val c = charUuid.toString()

        assertSame(s1c1, gatt.getCharacteristic(s, c), "no ids: the first match, as before")
        assertSame(s1c2, gatt.getCharacteristic(s, c, 10, 12))
        assertSame(s2c1, gatt.getCharacteristic(s, c, 20, 21))
        assertSame(s2c1, gatt.getCharacteristic(s, c, 20, null), "first of the second service")
        assertSame(s1c2, gatt.getCharacteristic(s, c, null, 12), "the characteristic id alone")
        assertNull(gatt.getCharacteristic(s, c, 10, 21), "21 is not in service 10")
        assertNull(gatt.getCharacteristic(s, c, 99, null))
    }

    @Test
    fun descriptorIdIsItsIndex() {
        val d = descUuid.toString()

        assertSame(d1, s1c1.getDescriptor(d, null))
        assertSame(d1, s1c1.getDescriptor(d, 0))
        assertSame(d2, s1c1.getDescriptor(d, 1))
        assertNull(s1c1.getDescriptor(d, 2))
        assertNull(s1c1.getDescriptor("00002902-0000-1000-8000-00805f9b34fb", 1), "UUID must match too")
        assertEquals(1, d2.instanceIndex)
    }

    @Test
    fun readReachesTheInstanceAndIgnoresTheOtherReply() {
        val plugin = plugin()
        val gatt = gatt()
        Mockito.`when`(gatt.readCharacteristic(s1c2)).thenReturn(true)
        plugin.gattRegistry().put(gatt)
        val reads = mutableListOf<Result<ByteArray>>()

        plugin.readValue(deviceAddress, serviceUuid.toString(), charUuid.toString(), 10, 12) {
            reads.add(it)
        }
        Mockito.verify(gatt).readCharacteristic(s1c2)

        // A reply for the first characteristic with the same UUIDs is not ours.
        plugin.onCharacteristicRead(gatt, s1c1, byteArrayOf(1), BluetoothGatt.GATT_SUCCESS)
        drainMainLooper()
        assertTrue(reads.isEmpty())

        plugin.onCharacteristicRead(gatt, s1c2, byteArrayOf(2), BluetoothGatt.GATT_SUCCESS)
        drainMainLooper()
        assertEquals(2.toByte(), reads.single().getOrThrow().single())
    }

    @Test
    fun unknownInstanceFailsWithCharacteristicNotFound() {
        val plugin = plugin()
        plugin.gattRegistry().put(gatt())
        val reads = mutableListOf<Result<ByteArray>>()

        plugin.readValue(deviceAddress, serviceUuid.toString(), charUuid.toString(), 10, 21) {
            reads.add(it)
        }

        assertEquals(
            BleShieldNativeErrorCode.CHARACTERISTIC_NOT_FOUND.raw.toString(),
            (reads.single().exceptionOrNull() as FlutterError).code
        )
    }

    @Test
    fun writeReplyOfTheOtherServiceIsNotOurs() {
        val plugin = plugin()
        val pending = plugin.getField<MutableList<WriteResultFuture>>("writeResultFutureList")
        val acks = mutableListOf<Result<Unit>>()
        pending.add(
            WriteResultFuture(
                deviceAddress,
                charUuid.toString(),
                serviceUuid.toString(),
                serviceInstanceId = 20,
                characteristicInstanceId = 21,
            ) { acks.add(it) }
        )

        plugin.onCharacteristicWrite(gatt(), s1c1, BluetoothGatt.GATT_SUCCESS)
        drainMainLooper()
        assertTrue(acks.isEmpty())

        plugin.onCharacteristicWrite(gatt(), s2c1, BluetoothGatt.GATT_SUCCESS)
        drainMainLooper()
        assertTrue(acks.single().isSuccess)
    }

    @Test
    fun descriptorReadReachesTheIndexAndIgnoresItsTwin() {
        val plugin = plugin()
        val gatt = gatt()
        Mockito.`when`(gatt.readDescriptor(d2)).thenReturn(true)
        plugin.gattRegistry().put(gatt)
        val reads = mutableListOf<Result<ByteArray>>()

        plugin.readDescriptorValue(
            deviceAddress,
            serviceUuid.toString(),
            charUuid.toString(),
            descUuid.toString(),
            10,
            11,
            1,
        ) { reads.add(it) }
        Mockito.verify(gatt).readDescriptor(d2)

        plugin.onDescriptorRead(gatt, d1, BluetoothGatt.GATT_SUCCESS, byteArrayOf(1))
        drainMainLooper()
        assertTrue(reads.isEmpty(), "the reply of the twin descriptor is not ours")

        plugin.onDescriptorRead(gatt, d2, BluetoothGatt.GATT_SUCCESS, byteArrayOf(2))
        drainMainLooper()
        assertEquals(2.toByte(), reads.single().getOrThrow().single())
    }
}
