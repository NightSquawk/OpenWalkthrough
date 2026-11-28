package org.openwalkthrough.android;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.util.UUID;

/** The system camera receives a grant for one fresh, app-private JPEG. */
public final class CaptureProvider extends ContentProvider {
    static final String AUTHORITY = "org.openwalkthrough.android.capture";
    static Uri create(Context context) throws IOException {
        File dir = new File(context.getCacheDir(), "reference-photos");
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("Camera storage is unavailable");
        File[] previous = dir.listFiles();
        if (previous != null) for (File f : previous) {
            if (System.currentTimeMillis() - f.lastModified() > 2L * 86400000) f.delete();
        }
        String name = UUID.randomUUID() + ".jpg";
        if (!new File(dir, name).createNewFile()) throw new IOException("Could not prepare a photo");
        return new Uri.Builder().scheme("content").authority(AUTHORITY).appendPath(name).build();
    }
    static File file(Context context, Uri uri) {
        if (!"content".equals(uri.getScheme()) || !AUTHORITY.equals(uri.getAuthority()) || uri.getPathSegments().size() != 1
                || !uri.getLastPathSegment().matches("[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\\.jpg")) {
            throw new IllegalArgumentException("Invalid capture file");
        }
        return new File(new File(context.getCacheDir(), "reference-photos"), uri.getLastPathSegment());
    }
    @Override public boolean onCreate() { return true; }
    @Override public String getType(Uri uri) { file(getContext(), uri); return "image/jpeg"; }
    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        File photo = file(getContext(), uri);
        if (!photo.exists()) throw new FileNotFoundException();
        int flags;
        if ("r".equals(mode)) flags = ParcelFileDescriptor.MODE_READ_ONLY;
        else if ("w".equals(mode) || "wt".equals(mode)) flags = ParcelFileDescriptor.MODE_WRITE_ONLY | ParcelFileDescriptor.MODE_TRUNCATE;
        else if ("rw".equals(mode) || "rwt".equals(mode)) flags = ParcelFileDescriptor.MODE_READ_WRITE | ("rwt".equals(mode) ? ParcelFileDescriptor.MODE_TRUNCATE : 0);
        else throw new FileNotFoundException("Unsupported mode");
        return ParcelFileDescriptor.open(photo, flags);
    }
    @Override public Cursor query(Uri uri, String[] columns, String where, String[] args, String order) {
        File photo = file(getContext(), uri);
        if (columns == null) columns = new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        MatrixCursor cursor = new MatrixCursor(columns);
        MatrixCursor.RowBuilder row = cursor.newRow();
        for (String col : columns) row.add(OpenableColumns.DISPLAY_NAME.equals(col) ? photo.getName() : OpenableColumns.SIZE.equals(col) ? photo.length() : null);
        return cursor;
    }
    @Override public Uri insert(Uri uri, ContentValues values) { throw new UnsupportedOperationException(); }
    @Override public int update(Uri uri, ContentValues values, String where, String[] args) { throw new UnsupportedOperationException(); }
    @Override public int delete(Uri uri, String where, String[] args) { throw new UnsupportedOperationException(); }
}
