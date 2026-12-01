package com.example.sms_trial

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.telephony.SmsManager
import android.telephony.SmsMessage
import android.telephony.SubscriptionManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.text.Normalizer
import java.util.concurrent.atomic.AtomicInteger

/**
 * VaniBlast Pro – native Android messaging bridge.
 *
 * Flutter  ──MethodChannel("com.vaniblast.pro/messaging")──►  this Activity
 *
 * Dart → Kotlin methods
 *   getSimCards()                → List<Map>   (slotIndex, subscriptionId, displayName, carrierName, ...)
 *   sendSms({requestId, phone, message, simSlot, subscriptionId?, deliveryReport, timeoutMs})
 *                                → Map {status: "sent"|"unconfirmed", parts, encoding, subscriptionId}
 *                                  or FlutterError(code = PERMISSION_DENIED | SIM_NOT_AVAILABLE |
 *                                  INVALID_ARGS | NO_TELEPHONY | SEND_FAILED | BUSY, ...)
 *
 * Kotlin → Dart callbacks (same channel, invoked on the main thread)
 *   onSmsDelivered({requestId, delivered: Boolean, status: Int})
 *
 * IMPORTANT DESIGN NOTES
 * - The MethodChannel result for sendSms is NOT completed when the message is handed to
 *   SmsManager. It is completed when the radio reports back for EVERY part via the
 *   sentIntent PendingIntents. That turns Flutter's "Sent" badge into a real radio-level
 *   confirmation instead of "queued".
 * - Encoding: Android picks the encoding per message in SmsMessage.calculateLength().
 *   Any character outside the GSM 03.38 alphabet (Devanagari, Tamil, Telugu, emoji,
 *   smart quotes…) switches the whole message to 16-bit UCS-2/UTF-16 (70 chars/part single,
 *   67 chars/part multipart). divideMessage() splits on code-point boundaries, so surrogate
 *   pairs (emoji) and Indic clusters are never cut in half at the PDU level.
 *   There is no public SDK API to force UCS-2 for a pure-GSM message, and none is needed:
 *   UCS-2 is chosen automatically whenever it is required.
 */
class MainActivity : FlutterActivity() {

    companion object {
        private const val CHANNEL = "com.vaniblast.pro/messaging"
        private const val ACTION_SMS_SENT = "com.vaniblast.pro.ACTION_SMS_SENT"
        private const val ACTION_SMS_DELIVERED = "com.vaniblast.pro.ACTION_SMS_DELIVERED"
        private const val EXTRA_REQUEST_ID = "vb_request_id"
        private const val EXTRA_PART_INDEX = "vb_part_index"
        private const val DEFAULT_TIMEOUT_MS = 60_000L

        /** Value of SmsMessage.calculateLength()[3] for 16-bit (UCS-2) encoding. */
        private const val ENCODING_16BIT = 3
    }

    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    /** Unique request codes so PendingIntents for different parts never collapse into one. */
    private val requestCodeSeq = AtomicInteger(10_000)

    /** In-flight sends waiting for radio callbacks. Only touched on the main thread. */
    private val inFlight = HashMap<String, SmsJob>()

    /** Sends that already returned to Dart but still wait for delivery reports. */
    private val awaitingDelivery = HashMap<String, DeliveryTracker>()

    private var receiverRegistered = false

    private class SmsJob(
        val requestId: String,
        val totalParts: Int,
        val result: MethodChannel.Result,
        val subscriptionId: Int,
        val encoding: String,
        val wantDelivery: Boolean,
    ) {
        var confirmedParts = 0
        var firstErrorCode: Int? = null
        var firstErrorDetail: Int? = null
        var replied = false
        var timeout: Runnable? = null
    }

    private class DeliveryTracker(val totalParts: Int) {
        var deliveredParts = 0
        var finished = false
    }

    // ---------------------------------------------------------------------------------------
    // Flutter wiring
    // ---------------------------------------------------------------------------------------

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        registerSmsReceiver()

        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "getSimCards" -> result.success(getSimCards())
                        "sendSms" -> sendSms(call, result)
                        else -> result.notImplemented()
                    }
                } catch (e: SecurityException) {
                    result.error("PERMISSION_DENIED", e.localizedMessage, null)
                } catch (e: Exception) {
                    result.error("NATIVE_ERROR", e.localizedMessage ?: e.toString(), null)
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        // Complete anything still pending so Dart futures never hang forever.
        inFlight.values.forEach { job ->
            job.timeout?.let { mainHandler.removeCallbacks(it) }
            if (!job.replied) {
                job.replied = true
                job.result.error("ACTIVITY_DESTROYED", "App closed before radio confirmation", null)
            }
        }
        inFlight.clear()
        awaitingDelivery.clear()
        if (receiverRegistered) {
            try { unregisterReceiver(smsReceiver) } catch (_: IllegalArgumentException) { }
            receiverRegistered = false
        }
        super.onDestroy()
    }

    // ---------------------------------------------------------------------------------------
    // SIM discovery  (SubscriptionManager → simSlotIndex ⇄ subscriptionId mapping)
    // ---------------------------------------------------------------------------------------

    /**
     * Returns every ACTIVE subscription. Dart shows "SIM 1 / SIM 2" from simSlotIndex
     * (0-based physical/eSIM slot) but sends the stable subscriptionId back when dispatching.
     *
     * Why both? simSlotIndex is what the user sees on the tray; subscriptionId is what
     * SmsManager needs. They are NOT the same number (subscriptionId is a DB row id that
     * grows every time a new SIM is inserted), which is the #1 source of "SIM 2 sends from
     * SIM 1" bugs.
     */
    @SuppressLint("MissingPermission")
    private fun getSimCards(): List<Map<String, Any?>> {
        if (!hasPermission(Manifest.permission.READ_PHONE_STATE)) {
            throw SecurityException("READ_PHONE_STATE not granted")
        }
        val sm = getSystemService(SubscriptionManager::class.java) ?: return emptyList()
        val defaultSmsSubId = SubscriptionManager.getDefaultSmsSubscriptionId()
        val list = sm.activeSubscriptionInfoList ?: return emptyList()

        return list
            .sortedBy { it.simSlotIndex }
            .map { info ->
                mapOf(
                    "slotIndex" to info.simSlotIndex,
                    "subscriptionId" to info.subscriptionId,
                    "displayName" to (info.displayName?.toString() ?: "SIM ${info.simSlotIndex + 1}"),
                    "carrierName" to (info.carrierName?.toString() ?: ""),
                    "countryIso" to (info.countryIso ?: ""),
                    "isEmbedded" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && info.isEmbedded),
                    "isDefaultSms" to (info.subscriptionId == defaultSmsSubId),
                    "selectable" to true,
                )
            }
    }

    /**
     * Resolves which subscription to send from.
     *  - subscriptionId >= 0 → used only if it is still active (SIM may have been ejected).
     *  - simSlot >= 0        → active subscription in that physical slot.
     *  - simSlot == -1       → system default SMS subscription (null here).
     * Never silently falls back to the other SIM: in enterprise use, sending from the wrong
     * number (different sender ID / tariff / DLT header) is worse than failing loudly.
     */
    @SuppressLint("MissingPermission")
    private fun resolveSubscriptionId(simSlot: Int, requestedSubId: Int?): Int? {
        if (simSlot < 0 && (requestedSubId == null || requestedSubId < 0)) return null

        if (!hasPermission(Manifest.permission.READ_PHONE_STATE)) {
            throw SecurityException("READ_PHONE_STATE is required to select a SIM slot")
        }
        val sm = getSystemService(SubscriptionManager::class.java)
            ?: throw IllegalStateException("SubscriptionManager unavailable")
        val active = sm.activeSubscriptionInfoList.orEmpty()

        if (requestedSubId != null && requestedSubId >= 0) {
            active.firstOrNull { it.subscriptionId == requestedSubId }?.let { return it.subscriptionId }
        }
        active.firstOrNull { it.simSlotIndex == simSlot }?.let { return it.subscriptionId }

        throw SimNotAvailableException(
            "No active SIM in slot ${simSlot + 1}. Active slots: " +
                active.joinToString { "${it.simSlotIndex + 1}" }.ifEmpty { "none" }
        )
    }

    private class SimNotAvailableException(message: String) : Exception(message)

    private fun smsManagerFor(subscriptionId: Int?): SmsManager {
        return if (subscriptionId != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                getSystemService(SmsManager::class.java).createForSubscriptionId(subscriptionId)
            } else {
                @Suppress("DEPRECATION")
                SmsManager.getSmsManagerForSubscriptionId(subscriptionId)
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                getSystemService(SmsManager::class.java)
            } else {
                @Suppress("DEPRECATION")
                SmsManager.getDefault()
            }
        }
    }

    // ---------------------------------------------------------------------------------------
    // SMS dispatch (Unicode-safe multipart)
    // ---------------------------------------------------------------------------------------

    private fun sendSms(call: MethodCall, result: MethodChannel.Result) {
        val requestId = call.argument<String>("requestId")
        val phone = call.argument<String>("phone")?.trim()
        val rawMessage = call.argument<String>("message")
        val simSlot = call.argument<Int>("simSlot") ?: -1
        val requestedSubId = call.argument<Int>("subscriptionId")
        val wantDelivery = call.argument<Boolean>("deliveryReport") ?: false
        val timeoutMs = call.argument<Int>("timeoutMs")?.toLong() ?: DEFAULT_TIMEOUT_MS

        if (requestId.isNullOrEmpty() || phone.isNullOrEmpty() || rawMessage.isNullOrEmpty()) {
            result.error("INVALID_ARGS", "requestId, phone and message are required", null)
            return
        }
        if (inFlight.containsKey(requestId)) {
            result.error("BUSY", "Request $requestId is already in flight", null)
            return
        }
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_TELEPHONY)) {
            result.error("NO_TELEPHONY", "This device cannot send SMS (no telephony hardware)", null)
            return
        }
        if (!hasPermission(Manifest.permission.SEND_SMS)) {
            result.error("PERMISSION_DENIED", "SEND_SMS permission not granted", null)
            return
        }

        val subscriptionId: Int? = try {
            resolveSubscriptionId(simSlot, requestedSubId)
        } catch (e: SimNotAvailableException) {
            result.error("SIM_NOT_AVAILABLE", e.message, null)
            return
        }

        // Dart strings arrive over the StandardMessageCodec as UTF-8 and are decoded into
        // java.lang.String (UTF-16) losslessly. We only:
        //  1. NFC-normalise (canonical composition → fewer code units, consistent rendering),
        //  2. strip U+FEFF BOM/zero-width-no-break that sneaks in from CSV headers/cells.
        // ZWJ (U+200D) / ZWNJ (U+200C) are deliberately KEPT: they are required for Indic
        // conjunct shaping and multi-codepoint emoji sequences.
        val message = Normalizer.normalize(rawMessage, Normalizer.Form.NFC).replace("﻿", "")

        val smsManager = smsManagerFor(subscriptionId)

        // Explicit ArrayList<String> – sendMultipartTextMessage requires ArrayList, and
        // divideMessage already returns one sized for the chosen encoding (153/67 per part).
        val parts: ArrayList<String> = smsManager.divideMessage(message)
        if (parts.isEmpty()) {
            result.error("INVALID_ARGS", "Message is empty after normalisation", null)
            return
        }

        val lengthInfo = SmsMessage.calculateLength(message, false)
        val encoding = if (lengthInfo[3] == ENCODING_16BIT) "UCS2" else "GSM7"

        val sentIntents = ArrayList<PendingIntent>(parts.size)
        val deliveryIntents: ArrayList<PendingIntent>? =
            if (wantDelivery) ArrayList(parts.size) else null
        for (i in parts.indices) {
            sentIntents.add(buildPendingIntent(ACTION_SMS_SENT, requestId, i))
            deliveryIntents?.add(buildPendingIntent(ACTION_SMS_DELIVERED, requestId, i))
        }

        val job = SmsJob(
            requestId = requestId,
            totalParts = parts.size,
            result = result,
            subscriptionId = subscriptionId ?: SubscriptionManager.getDefaultSmsSubscriptionId(),
            encoding = encoding,
            wantDelivery = wantDelivery,
        )
        inFlight[requestId] = job
        if (wantDelivery) awaitingDelivery[requestId] = DeliveryTracker(parts.size)

        try {
            if (parts.size == 1) {
                smsManager.sendTextMessage(
                    phone, null, parts[0], sentIntents[0], deliveryIntents?.get(0)
                )
            } else {
                smsManager.sendMultipartTextMessage(
                    phone, null, parts, sentIntents, deliveryIntents
                )
            }
        } catch (e: Exception) {
            inFlight.remove(requestId)
            awaitingDelivery.remove(requestId)
            result.error("SEND_FAILED", e.localizedMessage ?: e.toString(), null)
            return
        }

        // Watchdog: some OEM ROMs never fire sentIntent (e.g. when the system "This app is
        // sending a large number of messages" dialog is left open). Report "unconfirmed"
        // instead of leaving the Dart future hanging.
        val watchdog = Runnable {
            val pending = inFlight.remove(requestId) ?: return@Runnable
            if (!pending.replied) {
                pending.replied = true
                pending.result.success(
                    mapOf(
                        "status" to "unconfirmed",
                        "parts" to pending.totalParts,
                        "confirmedParts" to pending.confirmedParts,
                        "encoding" to pending.encoding,
                        "subscriptionId" to pending.subscriptionId,
                    )
                )
            }
        }
        job.timeout = watchdog
        mainHandler.postDelayed(watchdog, timeoutMs)
    }

    private fun buildPendingIntent(action: String, requestId: String, part: Int): PendingIntent {
        // Explicit (package-scoped) intent + unique data URI + unique request code:
        //  - explicit → required for Android 14+ safety rules and our NOT_EXPORTED receiver
        //  - unique data/request code → PendingIntents for different parts never merge
        val intent = Intent(action)
            .setPackage(packageName)
            .setData(Uri.parse("vaniblast://sms/$requestId/$part/$action"))
            .putExtra(EXTRA_REQUEST_ID, requestId)
            .putExtra(EXTRA_PART_INDEX, part)
        val flags = PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_IMMUTABLE
        return PendingIntent.getBroadcast(this, requestCodeSeq.incrementAndGet(), intent, flags)
    }

    // ---------------------------------------------------------------------------------------
    // Radio callbacks
    // ---------------------------------------------------------------------------------------

    private val smsReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val requestId = intent.getStringExtra(EXTRA_REQUEST_ID) ?: return
            when (intent.action) {
                ACTION_SMS_SENT -> onPartSent(requestId, resultCode, intent.getIntExtra("errorCode", -1))
                ACTION_SMS_DELIVERED -> onPartDelivered(requestId, intent)
            }
        }
    }

    private fun registerSmsReceiver() {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(ACTION_SMS_SENT)
            addAction(ACTION_SMS_DELIVERED)
            addDataScheme("vaniblast") // our intents carry a vaniblast:// data URI
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(smsReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(smsReceiver, filter)
        }
        receiverRegistered = true
    }

    private fun onPartSent(requestId: String, code: Int, errorDetail: Int) {
        val job = inFlight[requestId] ?: return
        job.confirmedParts++
        if (code != Activity.RESULT_OK && job.firstErrorCode == null) {
            job.firstErrorCode = code
            job.firstErrorDetail = errorDetail
        }
        if (job.confirmedParts < job.totalParts || job.replied) return

        // All parts reported → complete the Dart future exactly once.
        inFlight.remove(requestId)
        job.timeout?.let { mainHandler.removeCallbacks(it) }
        job.replied = true

        val err = job.firstErrorCode
        if (err == null) {
            job.result.success(
                mapOf(
                    "status" to "sent",
                    "parts" to job.totalParts,
                    "encoding" to job.encoding,
                    "subscriptionId" to job.subscriptionId,
                )
            )
        } else {
            awaitingDelivery.remove(requestId)
            job.result.error(
                "SEND_FAILED",
                describeSmsError(err),
                mapOf("resultCode" to err, "errorCode" to job.firstErrorDetail),
            )
        }
    }

    private fun onPartDelivered(requestId: String, intent: Intent) {
        val tracker = awaitingDelivery[requestId] ?: return
        if (tracker.finished) return

        // TP-Status from the SMS-STATUS-REPORT PDU (3GPP TS 23.040 §9.2.3.15):
        //   0x00–0x1F = delivered, 0x20–0x3F = still trying (ignore), ≥0x40 = permanent failure.
        val pdu = intent.getByteArrayExtra("pdu")
        val format = intent.getStringExtra("format")
        val status: Int = if (pdu != null) {
            try {
                SmsMessage.createFromPdu(pdu, format)?.status ?: 0
            } catch (_: Exception) { 0 }
        } else 0

        when {
            status in 0x20..0x3F -> return
            status >= 0x40 -> {
                tracker.finished = true
                awaitingDelivery.remove(requestId)
                notifyDart(requestId, delivered = false, status = status)
            }
            else -> {
                tracker.deliveredParts++
                if (tracker.deliveredParts >= tracker.totalParts) {
                    tracker.finished = true
                    awaitingDelivery.remove(requestId)
                    notifyDart(requestId, delivered = true, status = status)
                }
            }
        }
    }

    private fun notifyDart(requestId: String, delivered: Boolean, status: Int) {
        channel?.invokeMethod(
            "onSmsDelivered",
            mapOf("requestId" to requestId, "delivered" to delivered, "status" to status)
        )
    }

    /** Human-readable sentIntent result codes (SmsManager.RESULT_ERROR_*). */
    private fun describeSmsError(code: Int): String = when (code) {
        SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "Generic failure (carrier rejected or no credit/balance)"
        SmsManager.RESULT_ERROR_RADIO_OFF -> "Radio off (airplane mode?)"
        SmsManager.RESULT_ERROR_NULL_PDU -> "Null PDU (message could not be encoded)"
        SmsManager.RESULT_ERROR_NO_SERVICE -> "No network service on selected SIM"
        5 -> "Limit exceeded – user denied the 'sending many messages' system prompt"
        6 -> "Fixed Dialing Number (FDN) check failed"
        7, 8 -> "Short code not allowed"
        else -> "SMS failed (result code $code)"
    }

    private fun hasPermission(permission: String): Boolean =
        checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
}
