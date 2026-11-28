package org.openwalkthrough.android;

import java.net.URI;
import java.net.URISyntaxException;
import java.util.Locale;

/** Navigation and API requests are scoped to one explicit origin. */
final class ViewerOrigin {
    static final String OFFLINE = "https://appassets.androidplatform.net";
    final URI url;

    private ViewerOrigin(URI url) { this.url = url; }

    static ViewerOrigin parse(String value) {
        try {
            URI u = new URI(value.trim());
            if (!"https".equalsIgnoreCase(u.getScheme()) || u.getHost() == null || u.getRawUserInfo() != null
                    || u.getRawAuthority().endsWith(":") || u.getRawQuery() != null || u.getRawFragment() != null || u.getPort() == 0 || u.getPort() > 65535
                    || !("".equals(u.getRawPath()) || "/".equals(u.getRawPath()))) {
                throw new IllegalArgumentException();
            }
            return new ViewerOrigin(new URI("https", null, u.getHost().toLowerCase(Locale.ROOT),
                u.getPort() == 443 ? -1 : u.getPort(), null, null, null));
        } catch (URISyntaxException e) { throw new IllegalArgumentException(e); }
    }

    boolean contains(String value) {
        try {
            URI u = new URI(value);
            return "https".equalsIgnoreCase(u.getScheme()) && u.getRawUserInfo() == null
                && url.getHost().equalsIgnoreCase(u.getHost()) && (u.getPort() == 443 ? -1 : u.getPort()) == url.getPort();
        } catch (URISyntaxException e) { return false; }
    }

    static boolean isAssetPath(String raw) {
        return raw != null && raw.replace("%20", " ").matches("/[ A-Za-z0-9_@./+-]*") && !raw.contains("//")
            && !java.util.Arrays.asList(raw.split("/", -1)).contains("..")
            && !java.util.Arrays.asList(raw.split("/", -1)).contains(".");
    }
}
