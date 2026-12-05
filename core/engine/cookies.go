package engine

import (
	"encoding/json"
	"errors"
	"regexp"
	"strings"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	gmutil "go.mau.fi/mautrix-gmessages/pkg/libgm/util"
)

func defaultBrowserDetails() *gmproto.BrowserDetails {
	return &gmproto.BrowserDetails{
		UserAgent:   gmutil.UserAgent,
		BrowserType: gmproto.BrowserType_CHROME,
		OS:          "macOS",
		DeviceType:  gmproto.DeviceType_WEB,
	}
}

func friendlyPairingError(err error) string {
	switch {
	case errors.Is(err, libgm.ErrNoDevicesFound):
		return "No paired Android device found on this Google Account. Open Google Messages on your phone → profile picture → Device pairing, and sign in with the same Google Account."
	case errors.Is(err, libgm.ErrPhoneInactive):
		return "Google Messages on your phone hasn't connected recently. Open Google Messages on your phone, tap Device pairing, and try again."
	case errors.Is(err, libgm.ErrPairingInitTimeout):
		return "Your phone didn't respond in time. Keep Google Messages open on your phone with an active internet connection and try again."
	case errors.Is(err, events.ErrCallerNoPermission):
		return "Google didn't allow this account to pair with Messages for Web (common on Google Workspace or supervised accounts)."
	case errors.Is(err, libgm.ErrIncorrectEmoji):
		return "Wrong emoji selected on your phone — please try again."
	case errors.Is(err, libgm.ErrPairingCancelled):
		return "Pairing was cancelled on your phone."
	case errors.Is(err, libgm.ErrPairingTimeout):
		return "Pairing timed out waiting for emoji confirmation — please try again."
	case strings.Contains(err.Error(), "UNKNOWN_DO_NOT_USE"):
		return "Your phone rejected the pairing handshake. Make sure Google Messages is open on your phone (not enrolled in an incompatible beta), no other browser tab is pairing at the same time, and try again."
	default:
		return err.Error()
	}
}

var (
	curlCookieFlagRe = regexp.MustCompile(`(?i)(?:-b|--cookie)\s+(?:'([^']+)'|"([^"]+)")`)
	curlHeaderRe     = regexp.MustCompile(`(?i)-H\s+(?:'cookie:\s*([^']+)'|"cookie:\s*([^"]+)")`)
	cookieHeaderRe   = regexp.MustCompile(`(?im)^cookie:\s*(.+)$`)

	otpKeywordRe = regexp.MustCompile(`(?i)\b(code|otp|passcode|pin|verification|verify|security|login|sign[- ]?in|2fa|one[- ]?time|confirm|authentication)\b`)
	otpDigitsRe  = regexp.MustCompile(`\b(\d{4,8})\b`)
	otpDashRe    = regexp.MustCompile(`\b(\d{3}[-\s]\d{3})\b`)
	otpGPrefixRe = regexp.MustCompile(`\bG-(\d{6})\b`)
)

// ParseCookies extracts Google session cookies from multiple formats:
// 1. JSON map: {"SID": "...", "SAPISID": "..."}
// 2. JSON array (Cookie-Editor / EditThisCookie): [{"name":"SID","value":"..."}]
// 3. Copy as cURL snippet containing -H 'cookie: ...' or -b '...'
// 4. Raw HTTP Cookie header: "SID=...; HSID=...; SAPISID=..."
func ParseCookies(raw string) (map[string]string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, errors.New("empty cookie input")
	}

	// 1. JSON object map
	if strings.HasPrefix(trimmed, "{") {
		var m map[string]string
		if err := json.Unmarshal([]byte(trimmed), &m); err == nil && len(m) > 0 {
			return normalizeCookies(m)
		}
	}

	// 2. JSON array of cookie objects
	if strings.HasPrefix(trimmed, "[") {
		var list []struct {
			Name  string `json:"name"`
			Value string `json:"value"`
		}
		if err := json.Unmarshal([]byte(trimmed), &list); err == nil && len(list) > 0 {
			m := make(map[string]string, len(list))
			for _, item := range list {
				if item.Name != "" {
					m[item.Name] = item.Value
				}
			}
			return normalizeCookies(m)
		}
	}

	cookieStr := trimmed

	// 3. Copy as cURL
	if m := curlHeaderRe.FindStringSubmatch(trimmed); len(m) >= 3 {
		if m[1] != "" {
			cookieStr = m[1]
		} else {
			cookieStr = m[2]
		}
	} else if m := curlCookieFlagRe.FindStringSubmatch(trimmed); len(m) >= 3 {
		if m[1] != "" {
			cookieStr = m[1]
		} else {
			cookieStr = m[2]
		}
	} else if m := cookieHeaderRe.FindStringSubmatch(trimmed); len(m) >= 2 {
		cookieStr = m[1]
	}

	// 4. Parse semicolon-separated key=value pairs
	result := make(map[string]string)
	for _, part := range strings.Split(cookieStr, ";") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		idx := strings.IndexByte(part, '=')
		if idx <= 0 {
			continue
		}
		k := strings.TrimSpace(part[:idx])
		v := strings.TrimSpace(part[idx+1:])
		v = strings.Trim(v, `"'`)
		if k != "" && v != "" {
			result[k] = v
		}
	}
	return normalizeCookies(result)
}

func normalizeCookies(in map[string]string) (map[string]string, error) {
	if len(in) == 0 {
		return nil, errors.New("no valid cookies found in input")
	}
	// Require at least SAPISID or SID to authenticate with Google Messages Gaia pairing
	if in["SAPISID"] == "" && in["__Secure-3PAPISID"] != "" {
		in["SAPISID"] = in["__Secure-3PAPISID"]
	}
	if in["SAPISID"] == "" && in["SID"] == "" {
		return nil, errors.New("missing required Google auth cookies (SID / SAPISID). Make sure you copied cookies from a signed-in messages.google.com session")
	}
	return in, nil
}

// ExtractOTPCode detects 4-8 digit verification / 2FA codes in incoming messages.
func ExtractOTPCode(text string) string {
	if len(text) == 0 || len(text) > 400 {
		return ""
	}
	if m := otpGPrefixRe.FindStringSubmatch(text); len(m) == 2 {
		return m[1]
	}
	if !otpKeywordRe.MatchString(text) {
		return ""
	}
	if m := otpDashRe.FindStringSubmatch(text); len(m) == 2 {
		return strings.NewReplacer("-", "", " ", "").Replace(m[1])
	}
	matches := otpDigitsRe.FindAllStringSubmatch(text, -1)
	for _, m := range matches {
		code := m[1]
		// Skip obvious years like 2025, 2026
		if len(code) == 4 && (strings.HasPrefix(code, "19") || strings.HasPrefix(code, "20")) {
			continue
		}
		return code
	}
	return ""
}
