package com.levi.pocketdj.data.youtube

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Task
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * The person's YouTube account (iOS `GoogleAuth`, docs/design/youtube-source.md phase 6). Google Play services'
 * AuthorizationClient grants scope `youtube` to the "PocketDJ Android" OAuth client (matched by package + the Play
 * app-signing certificate); later calls return a fresh access token silently, so no refresh token is kept here.
 */
class YouTubeAccount(private val context: Context) {
    sealed interface Grant {
        data class Token(val accessToken: String) : Grant
        /** Google needs to ask the person: launch this, then pass the result to [finish]. */
        data class NeedsConsent(val intent: PendingIntent) : Grant
    }

    private val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private val _label = MutableStateFlow(prefs.getString(KEY_LABEL, null))
    /** "Signed in as <YouTube channel name>", or null. */
    val label: StateFlow<String?> = _label

    private val request: AuthorizationRequest =
        AuthorizationRequest.builder().setRequestedScopes(listOf(Scope(SCOPE))).build()

    suspend fun authorize(): Grant {
        val r = Identity.getAuthorizationClient(context).authorize(request).await()
        val pi = r.pendingIntent
        return if (r.hasResolution() && pi != null) Grant.NeedsConsent(pi) else Grant.Token(r.accessToken ?: error("no token"))
    }

    /** After the consent screen: the token, and remember the account name. */
    suspend fun finish(data: Intent?): String {
        val r: AuthorizationResult = Identity.getAuthorizationClient(context).getAuthorizationResultFromIntent(data)
        val token = r.accessToken ?: error("no token")
        remember(token)
        return token
    }

    /** A token for an already-signed-in person, without UI; null = ask again ([authorize] from a screen). */
    suspend fun silentToken(): String? = runCatching { (authorize() as? Grant.Token)?.accessToken }.getOrNull()

    suspend fun remember(token: String) {
        val name = runCatching { channelTitle(token) }.getOrNull() ?: "Google account"
        prefs.edit().putString(KEY_LABEL, name).apply()
        _label.value = name
    }

    suspend fun signOut() {
        silentToken()?.let { t ->
            withContext(Dispatchers.IO) {
                runCatching {
                    http.newCall(Request.Builder().url("https://oauth2.googleapis.com/revoke").post(FormBody.Builder().add("token", t).build()).build()).execute().close()
                }
            }
        }
        clearLocal()
    }

    fun clearLocal() { prefs.edit().clear().apply(); _label.value = null }

    private suspend fun channelTitle(token: String): String? {
        val (s, b) = YouTubeLibrary.httpGet("channels", mapOf("part" to "snippet", "mine" to "true"), token)
        if (s != 200) return null
        return Regex("\"title\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").find(b)?.groupValues?.get(1)
    }

    companion object {
        const val SCOPE = "https://www.googleapis.com/auth/youtube"
        const val PREFS = "pdj-youtube-account"
        private const val KEY_LABEL = "label"
        private val http by lazy { OkHttpClient.Builder().callTimeout(15, TimeUnit.SECONDS).build() }
    }
}

private suspend fun <T> Task<T>.await(): T = suspendCancellableCoroutine { c ->
    addOnSuccessListener { c.resume(it) }
    addOnFailureListener { c.resumeWithException(it) }
    addOnCanceledListener { c.cancel() }
}
