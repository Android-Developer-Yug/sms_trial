package com.example.sms_trial

import android.content.Context
import android.os.Build
import android.telephony.SmsManager
import android.telephony.SubscriptionInfo
import android.telephony.SubscriptionManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    private val CHANNEL = "com.example.sms_trial/sms"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "sendSMS") {
                val phone = call.argument<String>("phone")
                val rawMessage = call.argument<String>("message")
                val targetSlot = call.argument<Int>("simSlot") ?: 0

                if (!phone.isNullOrEmpty() && !rawMessage.isNullOrEmpty()) {
                    try {
                        // Unicode normalize & smart quotes fix
                        val message = rawMessage
                            .replace("“", "\"")
                            .replace("”", "\"")
                            .replace("’", "'")
                            .replace("‘", "'")

                        val subscriptionManager = getSystemService(Context.TELEPHONY_SUBSCRIPTION_SERVICE) as SubscriptionManager
                        val activeSubscriptions: List<SubscriptionInfo>? = subscriptionManager.activeSubscriptionInfoList

                        var targetSubId: Int? = null

                        if (activeSubscriptions != null) {
                            for (info in activeSubscriptions) {
                                if (info.simSlotIndex == targetSlot) {
                                    targetSubId = info.subscriptionId
                                    break
                                }
                            }
                            if (targetSubId == null && activeSubscriptions.size > targetSlot) {
                                targetSubId = activeSubscriptions[targetSlot].subscriptionId
                            }
                        }

                        val smsManager: SmsManager = if (targetSubId != null && targetSubId != -1) {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                                getSystemService(SmsManager::class.java).createForSubscriptionId(targetSubId)
                            } else {
                                @Suppress("DEPRECATION")
                                SmsManager.getSmsManagerForSubscriptionId(targetSubId)
                            }
                        } else {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                                getSystemService(SmsManager::class.java)
                            } else {
                                @Suppress("DEPRECATION")
                                SmsManager.getDefault()
                            }
                        }

                        // Explicit ArrayList format for Unicode/Hindi Safety
                        val parts: ArrayList<String> = smsManager.divideMessage(message)

                        if (parts.size > 1) {
                            smsManager.sendMultipartTextMessage(phone, null, parts, null, null)
                        } else {
                            smsManager.sendTextMessage(phone, null, message, null, null)
                        }

                        result.success("SMS Sent Successfully")
                    } catch (e: Exception) {
                        result.error("SMS_FAILED", e.localizedMessage, null)
                    }
                } else {
                    result.error("INVALID_ARGS", "Phone or message is empty", null)
                }
            } else {
                result.notImplemented()
            }
        }
    }
}