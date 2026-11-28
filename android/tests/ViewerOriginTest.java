package org.openwalkthrough.android;

public final class ViewerOriginTest {
    public static void main(String[] args) {
        ViewerOrigin origin = ViewerOrigin.parse(" HTTPS://Library.Example:443/ ");
        check(origin.url.toString().equals("https://library.example"));
        check(origin.contains("https://library.example/api/v1/scans?x=1"));
        check(!origin.contains("https://library.example:8080/api/v1/scans"));
        check(!origin.contains("https://library.example@other.example/file"));
        check(!origin.contains("https://library.example.other.example/file"));
        check(ViewerOrigin.parse("https://[::1]:9443").contains("https://[::1]:9443/assets/js"));
        for (String bad : new String[]{"http://library.example", "https://u:p@library.example", "file:///etc/passwd", "https://library.example/#token", "https://library.example/path", "https://library.example?token", "//library.example", "https://library.example:99999"}) {
            try { ViewerOrigin.parse(bad); throw new AssertionError(bad); } catch (IllegalArgumentException expected) { }
        }
        for (String bad : new String[]{"//files", "/../files", "/a/../../files", "/a%2fb", "/a\\b", "/./x"}) check(!ViewerOrigin.isAssetPath(bad));
        check(ViewerOrigin.isAssetPath("/assets/Inter-09_W.woff2"));
        System.out.println("Android origin and asset-path checks passed");
    }
    static void check(boolean value) { if (!value) throw new AssertionError(); }
}
