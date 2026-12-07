#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <gio/gio.h>
#include <gio/gunixsocketaddress.h>
#include <glib.h>
#include <math.h>
#include <mpv/client.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define HELIOS_BUS_PREFIX "org.mpris.MediaPlayer2.helios.instance"
#define MPRIS_OBJECT_PATH "/org/mpris/MediaPlayer2"
#define MPRIS_ROOT_IFACE "org.mpris.MediaPlayer2"
#define MPRIS_PLAYER_IFACE "org.mpris.MediaPlayer2.Player"
#define NOTRACK_PATH "/org/mpris/MediaPlayer2/TrackList/NoTrack"

typedef enum {
    PROP_NONE = 0,
    PROP_PAUSE,
    PROP_IDLE_ACTIVE,
    PROP_FULLSCREEN,
    PROP_SEEKABLE,
    PROP_VOLUME,
    PROP_SPEED,
    PROP_DURATION,
    PROP_LOOP_FILE,
    PROP_LOOP_PLAYLIST,
    PROP_PLAYLIST_POS,
    PROP_PLAYLIST_COUNT,
    PROP_MEDIA_TITLE,
    PROP_FILENAME,
    PROP_PATH,
    PROP_METADATA
} ObservedProp;

typedef enum {
    LOOP_NONE = 0,
    LOOP_TRACK,
    LOOP_PLAYLIST
} LoopMode;

typedef struct {
    mpv_handle *mpv;
    GMainContext *ctx;
    GMainLoop *loop;
    GDBusConnection *conn;
    GDBusNodeInfo *introspection;
    guint root_reg_id;
    guint player_reg_id;
    guint bus_owner_id;

    volatile gint wakeup_pending;
    gboolean shutting_down;

    /* Player state */
    gboolean paused;
    gboolean idle_active;
    gboolean fullscreen;
    gboolean seekable;
    gboolean shuffle;
    gboolean loop_file_inf;
    gboolean loop_playlist_inf;
    gdouble volume;   /* 0.0 .. max_volume */
    gdouble rate;     /* 0.01 .. 100.0 */
    gdouble duration; /* seconds */
    gint64 playlist_pos;
    gint64 playlist_count;
    guint32 track_counter;

    /* Strings for metadata */
    gchar *track_id;
    gchar *media_title;
    gchar *filename;
    gchar *path;
    gchar *artist;
    gchar *album;

    /* Batched property notifications */
    gboolean dirty_fullscreen;
    gboolean dirty_playback_status;
    gboolean dirty_loop_status;
    gboolean dirty_rate;
    gboolean dirty_shuffle;
    gboolean dirty_volume;
    gboolean dirty_can_seek;
    gboolean dirty_can_go_next;
    gboolean dirty_can_go_prev;
    gboolean dirty_metadata;
    gboolean dirty_seeked;

    /* Hyprland special:minimized watcher */
    gchar *hypr_cmd_sock;
    gchar *hypr_ev_sock;
    gchar *hypr_window_addr;
    GSocketConnection *hypr_conn;
    GDataInputStream *hypr_stream;
    GCancellable *hypr_cancel;
    gboolean hypr_minimized;
    gboolean hypr_minimized_known;
} HeliosMpris;

static const gchar MPRIS_INTROSPECTION_XML[] =
    "<node>"
    "  <interface name='org.mpris.MediaPlayer2'>"
    "    <method name='Raise'/>"
    "    <method name='Quit'/>"
    "    <property name='CanQuit' type='b' access='read'/>"
    "    <property name='Fullscreen' type='b' access='readwrite'/>"
    "    <property name='CanSetFullscreen' type='b' access='read'/>"
    "    <property name='CanRaise' type='b' access='read'/>"
    "    <property name='HasTrackList' type='b' access='read'/>"
    "    <property name='Identity' type='s' access='read'/>"
    "    <property name='DesktopEntry' type='s' access='read'/>"
    "    <property name='SupportedUriSchemes' type='as' access='read'/>"
    "    <property name='SupportedMimeTypes' type='as' access='read'/>"
    "  </interface>"
    "  <interface name='org.mpris.MediaPlayer2.Player'>"
    "    <method name='Next'/>"
    "    <method name='Previous'/>"
    "    <method name='Pause'/>"
    "    <method name='PlayPause'/>"
    "    <method name='Stop'/>"
    "    <method name='Play'/>"
    "    <method name='Seek'>"
    "      <arg name='Offset' type='x' direction='in'/>"
    "    </method>"
    "    <method name='SetPosition'>"
    "      <arg name='TrackId' type='o' direction='in'/>"
    "      <arg name='Position' type='x' direction='in'/>"
    "    </method>"
    "    <method name='OpenUri'>"
    "      <arg name='Uri' type='s' direction='in'/>"
    "    </method>"
    "    <signal name='Seeked'>"
    "      <arg name='Position' type='x'/>"
    "    </signal>"
    "    <property name='PlaybackStatus' type='s' access='read'/>"
    "    <property name='LoopStatus' type='s' access='readwrite'/>"
    "    <property name='Rate' type='d' access='readwrite'/>"
    "    <property name='Shuffle' type='b' access='readwrite'/>"
    "    <property name='Metadata' type='a{sv}' access='read'/>"
    "    <property name='Volume' type='d' access='readwrite'/>"
    "    <property name='Position' type='x' access='read'/>"
    "    <property name='MinimumRate' type='d' access='read'/>"
    "    <property name='MaximumRate' type='d' access='read'/>"
    "    <property name='CanGoNext' type='b' access='read'/>"
    "    <property name='CanGoPrevious' type='b' access='read'/>"
    "    <property name='CanPlay' type='b' access='read'/>"
    "    <property name='CanPause' type='b' access='read'/>"
    "    <property name='CanSeek' type='b' access='read'/>"
    "    <property name='CanControl' type='b' access='read'/>"
    "  </interface>"
    "</node>";

static const gchar *const SUPPORTED_URI_SCHEMES[] = {
    "file",  "http",  "https", "ftp",  "ftps", "rtmp", "rtmps",
    "rtsp",  "rtsps", "mms",   "mmst", "mmsh", "rtp",  "sftp",
    "smb",   "webdav","webdavs","dvd", "bd",   "cdda", NULL
};

static const gchar *const SUPPORTED_MIME_TYPES[] = {
    "application/ogg", "application/x-ogg", "application/mxf",
    "audio/aac", "audio/flac", "audio/mp4", "audio/mpeg", "audio/ogg",
    "audio/opus", "audio/vorbis", "audio/wav", "audio/webm", "audio/x-matroska",
    "video/mp2t", "video/mp4", "video/mpeg", "video/ogg", "video/quicktime",
    "video/webm", "video/x-flv", "video/x-matroska", "video/x-msvideo",
    "video/x-ms-wmv", NULL
};

static gchar *sanitize_utf8(const gchar *str) {
    if (!str) {
        return NULL;
    }
    if (g_utf8_validate(str, -1, NULL)) {
        return g_strdup(str);
    }
    return g_utf8_make_valid(str, -1);
}

static void replace_sanitized_string(gchar **slot, const gchar *src) {
    gchar *clean = sanitize_utf8(src);
    if (g_strcmp0(*slot, clean) == 0) {
        g_free(clean);
        return;
    }
    g_free(*slot);
    *slot = clean;
}

static LoopMode get_loop_mode(const HeliosMpris *hm) {
    if (hm->loop_file_inf) {
        return LOOP_TRACK;
    }
    if (hm->loop_playlist_inf) {
        return LOOP_PLAYLIST;
    }
    return LOOP_NONE;
}

static const gchar *loop_mode_to_string(LoopMode mode) {
    switch (mode) {
    case LOOP_TRACK:
        return "Track";
    case LOOP_PLAYLIST:
        return "Playlist";
    case LOOP_NONE:
    default:
        return "None";
    }
}

static const gchar *get_playback_status(const HeliosMpris *hm) {
    if (hm->idle_active) {
        return "Stopped";
    }
    return hm->paused ? "Paused" : "Playing";
}

static gboolean get_can_seek(const HeliosMpris *hm) {
    return !hm->idle_active && hm->seekable;
}

static gboolean get_can_go_next(const HeliosMpris *hm) {
    if (hm->idle_active || hm->playlist_count <= 1 || hm->playlist_pos < 0) {
        return FALSE;
    }
    if (get_loop_mode(hm) == LOOP_PLAYLIST) {
        return TRUE;
    }
    return (hm->playlist_pos + 1) < hm->playlist_count;
}

static gboolean get_can_go_prev(const HeliosMpris *hm) {
    if (hm->idle_active || hm->playlist_count <= 1 || hm->playlist_pos < 0) {
        return FALSE;
    }
    if (get_loop_mode(hm) == LOOP_PLAYLIST) {
        return TRUE;
    }
    return hm->playlist_pos > 0;
}

static void update_track_id(HeliosMpris *hm) {
    gchar *next_id;
    if (hm->idle_active) {
        next_id = g_strdup(NOTRACK_PATH);
    } else {
        if (hm->track_counter == 0) {
            hm->track_counter = 1;
        }
        next_id = g_strdup_printf("/org/helios/Track/%u", hm->track_counter);
    }
    if (g_strcmp0(hm->track_id, next_id) != 0) {
        g_free(hm->track_id);
        hm->track_id = next_id;
        hm->dirty_metadata = TRUE;
    } else {
        g_free(next_id);
    }
}

static gboolean is_valid_yt_id(const gchar *s) {
    if (!s) {
        return FALSE;
    }
    for (gsize i = 0; i < 11; i++) {
        gchar c = s[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              (c >= '0' && c <= '9') || c == '-' || c == '_')) {
            return FALSE;
        }
    }
    gchar after = s[11];
    return after == '\0' || after == '&' || after == '?' || after == '#' || after == '/';
}

static gchar *extract_youtube_art_url(const gchar *url) {
    if (!url || !strstr(url, "://")) {
        return NULL;
    }

    const gchar *candidate = NULL;
    const gchar *p;

    if (strstr(url, "youtube.com/") || strstr(url, "youtube-nocookie.com/")) {
        p = strstr(url, "?v=");
        if (!p) {
            p = strstr(url, "&v=");
        }
        if (p) {
            candidate = p + 3;
        } else if ((p = strstr(url, "/shorts/")) != NULL) {
            candidate = p + 8;
        } else if ((p = strstr(url, "/live/")) != NULL) {
            candidate = p + 6;
        } else if ((p = strstr(url, "/embed/")) != NULL) {
            candidate = p + 7;
        }
    } else if ((p = strstr(url, "youtu.be/")) != NULL) {
        candidate = p + 9;
    }

    if (candidate && is_valid_yt_id(candidate)) {
        gchar id_buf[12];
        memcpy(id_buf, candidate, 11);
        id_buf[11] = '\0';
        return g_strdup_printf("https://i.ytimg.com/vi/%s/hqdefault.jpg", id_buf);
    }
    return NULL;
}

static gchar *resolve_local_abs_path(mpv_handle *mpv, const gchar *raw_path) {
    if (!raw_path || *raw_path == '\0') {
        return NULL;
    }
    if (g_path_is_absolute(raw_path)) {
        return g_strdup(raw_path);
    }
    char *workdir = NULL;
    if (mpv_get_property(mpv, "working-directory", MPV_FORMAT_STRING, &workdir) >= 0 && workdir) {
        gchar *joined = g_build_filename(workdir, raw_path, NULL);
        mpv_free(workdir);
        return joined;
    }
    if (workdir) {
        mpv_free(workdir);
    }
    return NULL;
}

static gchar *find_local_cover_art_url(const gchar *abs_path) {
    static const gchar *const cover_names[] = {
        "cover.jpg",  "cover.png",  "cover.webp", "folder.jpg", "folder.png",
        "front.jpg",  "front.png",  "album.jpg",  "album.png",  "Cover.jpg",
        "Folder.jpg", NULL
    };

    if (!abs_path) {
        return NULL;
    }
    gchar *dir = g_path_get_dirname(abs_path);
    if (!dir) {
        return NULL;
    }

    gchar *uri = NULL;
    for (gsize i = 0; cover_names[i] != NULL; i++) {
        gchar *cand = g_build_filename(dir, cover_names[i], NULL);
        if (g_file_test(cand, G_FILE_TEST_IS_REGULAR)) {
            uri = g_filename_to_uri(cand, NULL, NULL);
            g_free(cand);
            break;
        }
        g_free(cand);
    }

    g_free(dir);
    return uri;
}

static GVariant *build_metadata_variant(HeliosMpris *hm) {
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));

    const gchar *tid = (hm->track_id && g_variant_is_object_path(hm->track_id))
                           ? hm->track_id
                           : NOTRACK_PATH;
    g_variant_builder_add(&b, "{sv}", "mpris:trackid", g_variant_new_object_path(tid));

    if (hm->idle_active) {
        return g_variant_builder_end(&b);
    }

    if (hm->duration > 0.0 && isfinite(hm->duration)) {
        gdouble len_us = hm->duration * 1000000.0;
        if (len_us > 0.0 && len_us < (gdouble)G_MAXINT64) {
            g_variant_builder_add(&b, "{sv}", "mpris:length",
                                  g_variant_new_int64((gint64)len_us));
        }
    }

    const gchar *title = NULL;
    if (hm->media_title && *hm->media_title) {
        title = hm->media_title;
    } else if (hm->filename && *hm->filename) {
        title = hm->filename;
    } else {
        title = "Helios";
    }
    g_variant_builder_add(&b, "{sv}", "xesam:title", g_variant_new_string(title));

    if (hm->artist && *hm->artist) {
        GVariantBuilder ab;
        g_variant_builder_init(&ab, G_VARIANT_TYPE("as"));
        g_variant_builder_add(&ab, "s", hm->artist);
        g_variant_builder_add(&b, "{sv}", "xesam:artist", g_variant_builder_end(&ab));
    }

    if (hm->album && *hm->album) {
        g_variant_builder_add(&b, "{sv}", "xesam:album", g_variant_new_string(hm->album));
    }

    if (hm->path && *hm->path) {
        gchar *art_url = NULL;
        if (strstr(hm->path, "://")) {
            g_variant_builder_add(&b, "{sv}", "xesam:url", g_variant_new_string(hm->path));
            art_url = extract_youtube_art_url(hm->path);
        } else if (g_ascii_strncasecmp(hm->path, "av://", 5) != 0) {
            gchar *abs_path = resolve_local_abs_path(hm->mpv, hm->path);
            if (abs_path) {
                gchar *file_uri = g_filename_to_uri(abs_path, NULL, NULL);
                if (file_uri) {
                    g_variant_builder_add(&b, "{sv}", "xesam:url",
                                          g_variant_new_string(file_uri));
                    g_free(file_uri);
                }
                art_url = find_local_cover_art_url(abs_path);
                g_free(abs_path);
            }
        }
        if (art_url) {
            g_variant_builder_add(&b, "{sv}", "mpris:artUrl", g_variant_new_string(art_url));
            g_free(art_url);
        }
    }

    return g_variant_builder_end(&b);
}

static gint64 query_position_us(HeliosMpris *hm) {
    if (hm->idle_active) {
        return 0;
    }
    double pos = 0.0;
    if (mpv_get_property(hm->mpv, "time-pos", MPV_FORMAT_DOUBLE, &pos) < 0 ||
        !isfinite(pos) || pos <= 0.0) {
        return 0;
    }
    double pos_us = pos * 1000000.0;
    if (pos_us >= (double)G_MAXINT64) {
        return G_MAXINT64;
    }
    return (gint64)pos_us;
}

static gdouble get_volume_max_ratio(mpv_handle *mpv) {
    double vmax = 125.0;
    if (mpv_get_property(mpv, "volume-max", MPV_FORMAT_DOUBLE, &vmax) >= 0 &&
        isfinite(vmax) && vmax >= 100.0 && vmax <= 1000.0) {
        return vmax / 100.0;
    }
    return 1.25;
}

static void parse_mpv_metadata_node(HeliosMpris *hm, const mpv_node *node) {
    const gchar *artist = NULL;
    const gchar *album_artist = NULL;
    const gchar *uploader = NULL;
    const gchar *channel = NULL;
    const gchar *album = NULL;

    if (node && node->format == MPV_FORMAT_NODE_MAP && node->u.list) {
        const mpv_node_list *list = node->u.list;
        for (int i = 0; i < list->num; i++) {
            const char *k = list->keys[i];
            const mpv_node *v = &list->values[i];
            if (!k || v->format != MPV_FORMAT_STRING || !v->u.string || !*v->u.string) {
                continue;
            }
            if (g_ascii_strcasecmp(k, "artist") == 0) {
                artist = v->u.string;
            } else if (g_ascii_strcasecmp(k, "album_artist") == 0) {
                album_artist = v->u.string;
            } else if (g_ascii_strcasecmp(k, "uploader") == 0) {
                uploader = v->u.string;
            } else if (g_ascii_strcasecmp(k, "channel") == 0) {
                channel = v->u.string;
            } else if (g_ascii_strcasecmp(k, "album") == 0) {
                album = v->u.string;
            }
        }
    }

    const gchar *chosen_artist = artist ? artist
                                        : (album_artist ? album_artist
                                                        : (uploader ? uploader : channel));
    gchar *old_artist = g_strdup(hm->artist);
    gchar *old_album = g_strdup(hm->album);

    replace_sanitized_string(&hm->artist, chosen_artist);
    replace_sanitized_string(&hm->album, album);

    if (g_strcmp0(old_artist, hm->artist) != 0 || g_strcmp0(old_album, hm->album) != 0) {
        hm->dirty_metadata = TRUE;
    }

    g_free(old_artist);
    g_free(old_album);
}

static void emit_seeked(HeliosMpris *hm) {
    if (!hm->conn || hm->shutting_down || hm->idle_active) {
        return;
    }
    gint64 pos_us = query_position_us(hm);
    g_dbus_connection_emit_signal(
        hm->conn, NULL, MPRIS_OBJECT_PATH, MPRIS_PLAYER_IFACE, "Seeked",
        g_variant_new("(x)", pos_us), NULL);
}

static void flush_dirty_signals(HeliosMpris *hm) {
    if (!hm->conn || hm->shutting_down) {
        return;
    }

    if (hm->dirty_fullscreen) {
        GVariantBuilder changed;
        GVariantBuilder invalidated;
        g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
        g_variant_builder_init(&invalidated, G_VARIANT_TYPE("as"));
        g_variant_builder_add(&changed, "{sv}", "Fullscreen",
                              g_variant_new_boolean(hm->fullscreen));
        g_dbus_connection_emit_signal(
            hm->conn, NULL, MPRIS_OBJECT_PATH, "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
            g_variant_new("(s@a{sv}@as)", MPRIS_ROOT_IFACE,
                          g_variant_builder_end(&changed),
                          g_variant_builder_end(&invalidated)),
            NULL);
        hm->dirty_fullscreen = FALSE;
    }

    if (hm->dirty_playback_status || hm->dirty_loop_status || hm->dirty_rate ||
        hm->dirty_shuffle || hm->dirty_volume || hm->dirty_can_seek ||
        hm->dirty_can_go_next || hm->dirty_can_go_prev || hm->dirty_metadata) {
        GVariantBuilder changed;
        GVariantBuilder invalidated;
        g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
        g_variant_builder_init(&invalidated, G_VARIANT_TYPE("as"));

        if (hm->dirty_playback_status) {
            g_variant_builder_add(&changed, "{sv}", "PlaybackStatus",
                                  g_variant_new_string(get_playback_status(hm)));
        }
        if (hm->dirty_loop_status) {
            g_variant_builder_add(&changed, "{sv}", "LoopStatus",
                                  g_variant_new_string(loop_mode_to_string(get_loop_mode(hm))));
        }
        if (hm->dirty_rate) {
            g_variant_builder_add(&changed, "{sv}", "Rate", g_variant_new_double(hm->rate));
        }
        if (hm->dirty_shuffle) {
            g_variant_builder_add(&changed, "{sv}", "Shuffle",
                                  g_variant_new_boolean(hm->shuffle));
        }
        if (hm->dirty_volume) {
            g_variant_builder_add(&changed, "{sv}", "Volume", g_variant_new_double(hm->volume));
        }
        if (hm->dirty_can_seek) {
            g_variant_builder_add(&changed, "{sv}", "CanSeek",
                                  g_variant_new_boolean(get_can_seek(hm)));
        }
        if (hm->dirty_can_go_next) {
            g_variant_builder_add(&changed, "{sv}", "CanGoNext",
                                  g_variant_new_boolean(get_can_go_next(hm)));
        }
        if (hm->dirty_can_go_prev) {
            g_variant_builder_add(&changed, "{sv}", "CanGoPrevious",
                                  g_variant_new_boolean(get_can_go_prev(hm)));
        }
        if (hm->dirty_metadata) {
            g_variant_builder_add(&changed, "{sv}", "Metadata", build_metadata_variant(hm));
        }

        g_dbus_connection_emit_signal(
            hm->conn, NULL, MPRIS_OBJECT_PATH, "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
            g_variant_new("(s@a{sv}@as)", MPRIS_PLAYER_IFACE,
                          g_variant_builder_end(&changed),
                          g_variant_builder_end(&invalidated)),
            NULL);

        hm->dirty_playback_status = FALSE;
        hm->dirty_loop_status = FALSE;
        hm->dirty_rate = FALSE;
        hm->dirty_shuffle = FALSE;
        hm->dirty_volume = FALSE;
        hm->dirty_can_seek = FALSE;
        hm->dirty_can_go_next = FALSE;
        hm->dirty_can_go_prev = FALSE;
        hm->dirty_metadata = FALSE;
    }

    if (hm->dirty_seeked) {
        emit_seeked(hm);
        hm->dirty_seeked = FALSE;
    }
}

static void process_property_event(HeliosMpris *hm, uint64_t id, const mpv_event_property *prop) {
    if (!prop) {
        return;
    }

    switch ((ObservedProp)id) {
    case PROP_PAUSE:
        if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            gboolean v = (*(int *)prop->data) != 0;
            if (hm->paused != v) {
                hm->paused = v;
                hm->dirty_playback_status = TRUE;
            }
        }
        break;

    case PROP_IDLE_ACTIVE:
        if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            gboolean v = (*(int *)prop->data) != 0;
            if (hm->idle_active != v) {
                hm->idle_active = v;
                update_track_id(hm);
                hm->dirty_playback_status = TRUE;
                hm->dirty_can_seek = TRUE;
                hm->dirty_can_go_next = TRUE;
                hm->dirty_can_go_prev = TRUE;
                hm->dirty_metadata = TRUE;
            }
        }
        break;

    case PROP_FULLSCREEN:
        if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            gboolean v = (*(int *)prop->data) != 0;
            if (hm->fullscreen != v) {
                hm->fullscreen = v;
                hm->dirty_fullscreen = TRUE;
            }
        }
        break;

    case PROP_SEEKABLE:
        if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            gboolean v = (*(int *)prop->data) != 0;
            if (hm->seekable != v) {
                hm->seekable = v;
                hm->dirty_can_seek = TRUE;
            }
        }
        break;

    case PROP_VOLUME:
        if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
            double raw = *(double *)prop->data;
            gdouble ratio = isfinite(raw) && raw >= 0.0 ? raw / 100.0 : 0.0;
            if (fabs(hm->volume - ratio) > 1e-4) {
                hm->volume = ratio;
                hm->dirty_volume = TRUE;
            }
        }
        break;

    case PROP_SPEED:
        if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
            double raw = *(double *)prop->data;
            gdouble clamped = isfinite(raw) ? CLAMP(raw, 0.01, 100.0) : 1.0;
            if (fabs(hm->rate - clamped) > 1e-4) {
                hm->rate = clamped;
                hm->dirty_rate = TRUE;
            }
        }
        break;

    case PROP_DURATION: {
        gdouble dur = 0.0;
        if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
            double raw = *(double *)prop->data;
            if (isfinite(raw) && raw > 0.0) {
                dur = raw;
            }
        }
        if (fabs(hm->duration - dur) > 1e-3) {
            hm->duration = dur;
            hm->dirty_metadata = TRUE;
        }
        break;
    }

    case PROP_LOOP_FILE: {
        gboolean inf = FALSE;
        if (prop->format == MPV_FORMAT_STRING && prop->data && *(char **)prop->data) {
            const char *s = *(char **)prop->data;
            inf = (g_strcmp0(s, "inf") == 0 || g_strcmp0(s, "yes") == 0);
        } else if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            inf = (*(int *)prop->data) != 0;
        }
        if (hm->loop_file_inf != inf) {
            hm->loop_file_inf = inf;
            hm->dirty_loop_status = TRUE;
        }
        break;
    }

    case PROP_LOOP_PLAYLIST: {
        gboolean inf = FALSE;
        if (prop->format == MPV_FORMAT_STRING && prop->data && *(char **)prop->data) {
            const char *s = *(char **)prop->data;
            inf = (g_strcmp0(s, "inf") == 0 || g_strcmp0(s, "yes") == 0);
        } else if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            inf = (*(int *)prop->data) != 0;
        }
        if (hm->loop_playlist_inf != inf) {
            hm->loop_playlist_inf = inf;
            hm->dirty_loop_status = TRUE;
            hm->dirty_can_go_next = TRUE;
            hm->dirty_can_go_prev = TRUE;
        }
        break;
    }

    case PROP_PLAYLIST_POS:
        if (prop->format == MPV_FORMAT_INT64 && prop->data) {
            gint64 v = *(int64_t *)prop->data;
            if (hm->playlist_pos != v) {
                hm->playlist_pos = v;
                hm->dirty_can_go_next = TRUE;
                hm->dirty_can_go_prev = TRUE;
            }
        }
        break;

    case PROP_PLAYLIST_COUNT:
        if (prop->format == MPV_FORMAT_INT64 && prop->data) {
            gint64 v = *(int64_t *)prop->data;
            if (hm->playlist_count != v) {
                hm->playlist_count = v;
                hm->dirty_can_go_next = TRUE;
                hm->dirty_can_go_prev = TRUE;
            }
        }
        break;

    case PROP_MEDIA_TITLE: {
        const char *s = (prop->format == MPV_FORMAT_STRING && prop->data) ? *(char **)prop->data : NULL;
        gchar *old = g_strdup(hm->media_title);
        replace_sanitized_string(&hm->media_title, s);
        if (g_strcmp0(old, hm->media_title) != 0) {
            hm->dirty_metadata = TRUE;
        }
        g_free(old);
        break;
    }

    case PROP_FILENAME: {
        const char *s = (prop->format == MPV_FORMAT_STRING && prop->data) ? *(char **)prop->data : NULL;
        gchar *old = g_strdup(hm->filename);
        replace_sanitized_string(&hm->filename, s);
        if (g_strcmp0(old, hm->filename) != 0) {
            hm->dirty_metadata = TRUE;
        }
        g_free(old);
        break;
    }

    case PROP_PATH: {
        const char *s = (prop->format == MPV_FORMAT_STRING && prop->data) ? *(char **)prop->data : NULL;
        gchar *old = g_strdup(hm->path);
        replace_sanitized_string(&hm->path, s);
        if (g_strcmp0(old, hm->path) != 0) {
            hm->dirty_metadata = TRUE;
        }
        g_free(old);
        break;
    }

    case PROP_METADATA:
        parse_mpv_metadata_node(hm, (prop->format == MPV_FORMAT_NODE && prop->data)
                                        ? (const mpv_node *)prop->data
                                        : NULL);
        break;

    case PROP_NONE:
    default:
        break;
    }
}

static gboolean on_mpv_events(gpointer user_data) {
    HeliosMpris *hm = (HeliosMpris *)user_data;
    g_atomic_int_set(&hm->wakeup_pending, 0);

    if (hm->shutting_down) {
        return G_SOURCE_REMOVE;
    }

    while (!hm->shutting_down) {
        mpv_event *ev = mpv_wait_event(hm->mpv, 0);
        if (!ev || ev->event_id == MPV_EVENT_NONE) {
            break;
        }

        switch (ev->event_id) {
        case MPV_EVENT_SHUTDOWN:
            hm->shutting_down = TRUE;
            g_main_loop_quit(hm->loop);
            return G_SOURCE_REMOVE;

        case MPV_EVENT_START_FILE:
            hm->track_counter++;
            if (hm->track_counter == 0) {
                hm->track_counter = 1;
            }
            update_track_id(hm);
            hm->dirty_metadata = TRUE;
            break;

        case MPV_EVENT_SEEK:
        case MPV_EVENT_PLAYBACK_RESTART:
            if (!hm->idle_active) {
                hm->dirty_seeked = TRUE;
            }
            break;

        case MPV_EVENT_PROPERTY_CHANGE:
            process_property_event(hm, ev->reply_userdata, (const mpv_event_property *)ev->data);
            break;

        default:
            break;
        }
    }

    flush_dirty_signals(hm);
    return G_SOURCE_REMOVE;
}

static void mpv_wakeup_cb(void *user_data) {
    HeliosMpris *hm = (HeliosMpris *)user_data;
    if (g_atomic_int_compare_and_exchange(&hm->wakeup_pending, 0, 1)) {
        g_main_context_invoke(hm->ctx, on_mpv_events, hm);
    }
}

static void root_method_call(GDBusConnection *conn,
                             const gchar *sender,
                             const gchar *obj_path,
                             const gchar *iface_name,
                             const gchar *method_name,
                             GVariant *params,
                             GDBusMethodInvocation *invocation,
                             gpointer user_data) {
    (void)conn;
    (void)sender;
    (void)obj_path;
    (void)iface_name;
    (void)params;
    HeliosMpris *hm = (HeliosMpris *)user_data;

    if (g_strcmp0(method_name, "Raise") == 0) {
        int val = 0;
        const gchar *hypr_sig = g_getenv("HYPRLAND_INSTANCE_SIGNATURE");
        mpv_set_property_async(hm->mpv, 0, "window-minimized", MPV_FORMAT_FLAG, &val);
        if (hypr_sig && *hypr_sig) {
            gchar *target = g_strdup_printf("pid:%d", (int)getpid());
            gchar *argv[] = {"hyprctl", "dispatch", "focuswindow", target, NULL};
            g_spawn_async(NULL, argv, NULL,
                          G_SPAWN_SEARCH_PATH | G_SPAWN_STDOUT_TO_DEV_NULL |
                              G_SPAWN_STDERR_TO_DEV_NULL,
                          NULL, NULL, NULL, NULL);
            g_free(target);
        }
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Quit") == 0) {
        const char *cmd[] = {"quit", NULL};
        mpv_command_async(hm->mpv, 0, cmd);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else {
        g_dbus_method_invocation_return_error(
            invocation, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD,
            "Unknown method %s", method_name);
    }
}

static GVariant *root_get_property(GDBusConnection *conn,
                                   const gchar *sender,
                                   const gchar *obj_path,
                                   const gchar *iface_name,
                                   const gchar *prop_name,
                                   GError **error,
                                   gpointer user_data) {
    (void)conn;
    (void)sender;
    (void)obj_path;
    (void)iface_name;
    (void)error;
    HeliosMpris *hm = (HeliosMpris *)user_data;

    if (g_strcmp0(prop_name, "CanQuit") == 0) {
        return g_variant_new_boolean(TRUE);
    }
    if (g_strcmp0(prop_name, "Fullscreen") == 0) {
        return g_variant_new_boolean(hm->fullscreen);
    }
    if (g_strcmp0(prop_name, "CanSetFullscreen") == 0) {
        return g_variant_new_boolean(TRUE);
    }
    if (g_strcmp0(prop_name, "CanRaise") == 0) {
        return g_variant_new_boolean(TRUE);
    }
    if (g_strcmp0(prop_name, "HasTrackList") == 0) {
        return g_variant_new_boolean(FALSE);
    }
    if (g_strcmp0(prop_name, "Identity") == 0) {
        return g_variant_new_string("Helios");
    }
    if (g_strcmp0(prop_name, "DesktopEntry") == 0) {
        return g_variant_new_string("helios");
    }
    if (g_strcmp0(prop_name, "SupportedUriSchemes") == 0) {
        return g_variant_new_strv(SUPPORTED_URI_SCHEMES, -1);
    }
    if (g_strcmp0(prop_name, "SupportedMimeTypes") == 0) {
        return g_variant_new_strv(SUPPORTED_MIME_TYPES, -1);
    }

    g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
                "Unknown property %s", prop_name);
    return NULL;
}

static gboolean root_set_property(GDBusConnection *conn,
                                  const gchar *sender,
                                  const gchar *obj_path,
                                  const gchar *iface_name,
                                  const gchar *prop_name,
                                  GVariant *value,
                                  GError **error,
                                  gpointer user_data) {
    (void)conn;
    (void)sender;
    (void)obj_path;
    (void)iface_name;
    HeliosMpris *hm = (HeliosMpris *)user_data;

    if (g_strcmp0(prop_name, "Fullscreen") == 0) {
        int val = g_variant_get_boolean(value) ? 1 : 0;
        mpv_set_property_async(hm->mpv, 0, "fullscreen", MPV_FORMAT_FLAG, &val);
        return TRUE;
    }

    g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_PROPERTY_READ_ONLY,
                "Property %s is not writable", prop_name);
    return FALSE;
}

static void player_method_call(GDBusConnection *conn,
                               const gchar *sender,
                               const gchar *obj_path,
                               const gchar *iface_name,
                               const gchar *method_name,
                               GVariant *params,
                               GDBusMethodInvocation *invocation,
                               gpointer user_data) {
    (void)conn;
    (void)sender;
    (void)obj_path;
    (void)iface_name;
    HeliosMpris *hm = (HeliosMpris *)user_data;

    if (g_strcmp0(method_name, "Next") == 0) {
        const char *cmd[] = {"playlist-next", "weak", NULL};
        mpv_command_async(hm->mpv, 0, cmd);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Previous") == 0) {
        const char *cmd[] = {"playlist-prev", "weak", NULL};
        mpv_command_async(hm->mpv, 0, cmd);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Pause") == 0) {
        int p = 1;
        mpv_set_property_async(hm->mpv, 0, "pause", MPV_FORMAT_FLAG, &p);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Play") == 0) {
        int p = 0;
        mpv_set_property_async(hm->mpv, 0, "pause", MPV_FORMAT_FLAG, &p);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "PlayPause") == 0) {
        const char *cmd[] = {"cycle", "pause", NULL};
        mpv_command_async(hm->mpv, 0, cmd);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Stop") == 0) {
        const char *cmd[] = {"stop", NULL};
        mpv_command_async(hm->mpv, 0, cmd);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Seek") == 0) {
        gint64 offset_us = 0;
        g_variant_get(params, "(x)", &offset_us);
        if (!hm->idle_active) {
            gchar num_buf[G_ASCII_DTOSTR_BUF_SIZE];
            g_ascii_dtostr(num_buf, sizeof(num_buf), (double)offset_us / 1000000.0);
            const char *cmd[] = {"seek", num_buf, "relative", NULL};
            mpv_command_async(hm->mpv, 0, cmd);
        }
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "SetPosition") == 0) {
        const gchar *req_track_id = NULL;
        gint64 pos_us = 0;
        g_variant_get(params, "(&ox)", &req_track_id, &pos_us);
        if (!hm->idle_active && pos_us >= 0 &&
            g_strcmp0(req_track_id, hm->track_id) == 0 &&
            (hm->duration <= 0.0 || ((double)pos_us / 1000000.0) <= hm->duration)) {
            gchar num_buf[G_ASCII_DTOSTR_BUF_SIZE];
            g_ascii_dtostr(num_buf, sizeof(num_buf), (double)pos_us / 1000000.0);
            const char *cmd[] = {"seek", num_buf, "absolute", NULL};
            mpv_command_async(hm->mpv, 0, cmd);
        }
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "OpenUri") == 0) {
        const gchar *uri = NULL;
        g_variant_get(params, "(&s)", &uri);
        if (uri && *uri) {
            const char *cmd[] = {"loadfile", uri, "replace", NULL};
            mpv_command_async(hm->mpv, 0, cmd);
            if (hm->paused) {
                int p = 0;
                mpv_set_property_async(hm->mpv, 0, "pause", MPV_FORMAT_FLAG, &p);
            }
        }
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else {
        g_dbus_method_invocation_return_error(
            invocation, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD,
            "Unknown method %s", method_name);
    }
}

static GVariant *player_get_property(GDBusConnection *conn,
                                     const gchar *sender,
                                     const gchar *obj_path,
                                     const gchar *iface_name,
                                     const gchar *prop_name,
                                     GError **error,
                                     gpointer user_data) {
    (void)conn;
    (void)sender;
    (void)obj_path;
    (void)iface_name;
    HeliosMpris *hm = (HeliosMpris *)user_data;

    if (g_strcmp0(prop_name, "PlaybackStatus") == 0) {
        return g_variant_new_string(get_playback_status(hm));
    }
    if (g_strcmp0(prop_name, "LoopStatus") == 0) {
        return g_variant_new_string(loop_mode_to_string(get_loop_mode(hm)));
    }
    if (g_strcmp0(prop_name, "Rate") == 0) {
        return g_variant_new_double(hm->rate);
    }
    if (g_strcmp0(prop_name, "Shuffle") == 0) {
        return g_variant_new_boolean(hm->shuffle);
    }
    if (g_strcmp0(prop_name, "Metadata") == 0) {
        return build_metadata_variant(hm);
    }
    if (g_strcmp0(prop_name, "Volume") == 0) {
        return g_variant_new_double(hm->volume);
    }
    if (g_strcmp0(prop_name, "Position") == 0) {
        return g_variant_new_int64(query_position_us(hm));
    }
    if (g_strcmp0(prop_name, "MinimumRate") == 0) {
        return g_variant_new_double(0.01);
    }
    if (g_strcmp0(prop_name, "MaximumRate") == 0) {
        return g_variant_new_double(100.0);
    }
    if (g_strcmp0(prop_name, "CanGoNext") == 0) {
        return g_variant_new_boolean(get_can_go_next(hm));
    }
    if (g_strcmp0(prop_name, "CanGoPrevious") == 0) {
        return g_variant_new_boolean(get_can_go_prev(hm));
    }
    if (g_strcmp0(prop_name, "CanPlay") == 0) {
        return g_variant_new_boolean(TRUE);
    }
    if (g_strcmp0(prop_name, "CanPause") == 0) {
        return g_variant_new_boolean(TRUE);
    }
    if (g_strcmp0(prop_name, "CanSeek") == 0) {
        return g_variant_new_boolean(get_can_seek(hm));
    }
    if (g_strcmp0(prop_name, "CanControl") == 0) {
        return g_variant_new_boolean(TRUE);
    }

    g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
                "Unknown property %s", prop_name);
    return NULL;
}

static gboolean player_set_property(GDBusConnection *conn,
                                    const gchar *sender,
                                    const gchar *obj_path,
                                    const gchar *iface_name,
                                    const gchar *prop_name,
                                    GVariant *value,
                                    GError **error,
                                    gpointer user_data) {
    (void)conn;
    (void)sender;
    (void)obj_path;
    (void)iface_name;
    HeliosMpris *hm = (HeliosMpris *)user_data;

    if (g_strcmp0(prop_name, "LoopStatus") == 0) {
        const gchar *mode = g_variant_get_string(value, NULL);
        if (g_strcmp0(mode, "None") == 0) {
            mpv_set_property_string(hm->mpv, "loop-file", "no");
            mpv_set_property_string(hm->mpv, "loop-playlist", "no");
            return TRUE;
        }
        if (g_strcmp0(mode, "Track") == 0) {
            mpv_set_property_string(hm->mpv, "loop-file", "inf");
            mpv_set_property_string(hm->mpv, "loop-playlist", "no");
            return TRUE;
        }
        if (g_strcmp0(mode, "Playlist") == 0) {
            mpv_set_property_string(hm->mpv, "loop-file", "no");
            mpv_set_property_string(hm->mpv, "loop-playlist", "inf");
            return TRUE;
        }
        g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
                    "Invalid LoopStatus: %s", mode ? mode : "(null)");
        return FALSE;
    }

    if (g_strcmp0(prop_name, "Rate") == 0) {
        gdouble r = g_variant_get_double(value);
        if (!isfinite(r)) {
            g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
                        "Non-finite Rate");
            return FALSE;
        }
        if (r <= 0.0) {
            int p = 1;
            mpv_set_property_async(hm->mpv, 0, "pause", MPV_FORMAT_FLAG, &p);
            return TRUE;
        }
        double clamped = CLAMP(r, 0.01, 100.0);
        mpv_set_property_async(hm->mpv, 0, "speed", MPV_FORMAT_DOUBLE, &clamped);
        return TRUE;
    }

    if (g_strcmp0(prop_name, "Shuffle") == 0) {
        gboolean shuf = g_variant_get_boolean(value);
        if (hm->shuffle != shuf) {
            hm->shuffle = shuf;
            const char *cmd[] = {shuf ? "playlist-shuffle" : "playlist-unshuffle", NULL};
            mpv_command_async(hm->mpv, 0, cmd);
            hm->dirty_shuffle = TRUE;
            flush_dirty_signals(hm);
        }
        return TRUE;
    }

    if (g_strcmp0(prop_name, "Volume") == 0) {
        gdouble v = g_variant_get_double(value);
        if (!isfinite(v)) {
            g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
                        "Non-finite Volume");
            return FALSE;
        }
        gdouble max_ratio = get_volume_max_ratio(hm->mpv);
        gdouble clamped = CLAMP(v, 0.0, max_ratio);
        double mpv_vol = clamped * 100.0;
        mpv_set_property_async(hm->mpv, 0, "volume", MPV_FORMAT_DOUBLE, &mpv_vol);
        if (clamped > 0.0) {
            int mute = 0;
            mpv_set_property_async(hm->mpv, 0, "mute", MPV_FORMAT_FLAG, &mute);
        }
        return TRUE;
    }

    g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_PROPERTY_READ_ONLY,
                "Property %s is not writable", prop_name);
    return FALSE;
}

static const GDBusInterfaceVTable ROOT_VTABLE = {
    .method_call = root_method_call,
    .get_property = root_get_property,
    .set_property = root_set_property,
};

static const GDBusInterfaceVTable PLAYER_VTABLE = {
    .method_call = player_method_call,
    .get_property = player_get_property,
    .set_property = player_set_property,
};

static void setup_mpv_observations(HeliosMpris *hm) {
    mpv_observe_property(hm->mpv, PROP_PAUSE, "pause", MPV_FORMAT_FLAG);
    mpv_observe_property(hm->mpv, PROP_IDLE_ACTIVE, "idle-active", MPV_FORMAT_FLAG);
    mpv_observe_property(hm->mpv, PROP_FULLSCREEN, "fullscreen", MPV_FORMAT_FLAG);
    mpv_observe_property(hm->mpv, PROP_SEEKABLE, "seekable", MPV_FORMAT_FLAG);
    mpv_observe_property(hm->mpv, PROP_VOLUME, "volume", MPV_FORMAT_DOUBLE);
    mpv_observe_property(hm->mpv, PROP_SPEED, "speed", MPV_FORMAT_DOUBLE);
    mpv_observe_property(hm->mpv, PROP_DURATION, "duration", MPV_FORMAT_DOUBLE);
    mpv_observe_property(hm->mpv, PROP_LOOP_FILE, "loop-file", MPV_FORMAT_STRING);
    mpv_observe_property(hm->mpv, PROP_LOOP_PLAYLIST, "loop-playlist", MPV_FORMAT_STRING);
    mpv_observe_property(hm->mpv, PROP_PLAYLIST_POS, "playlist-pos", MPV_FORMAT_INT64);
    mpv_observe_property(hm->mpv, PROP_PLAYLIST_COUNT, "playlist-count", MPV_FORMAT_INT64);
    mpv_observe_property(hm->mpv, PROP_MEDIA_TITLE, "media-title", MPV_FORMAT_STRING);
    mpv_observe_property(hm->mpv, PROP_FILENAME, "filename", MPV_FORMAT_STRING);
    mpv_observe_property(hm->mpv, PROP_PATH, "path", MPV_FORMAT_STRING);
    mpv_observe_property(hm->mpv, PROP_METADATA, "metadata", MPV_FORMAT_NODE);
}

static const gchar *strip_hex_prefix(const gchar *addr) {
    if (addr && (addr[0] == '0') && (addr[1] == 'x' || addr[1] == 'X')) {
        return addr + 2;
    }
    return addr;
}

static void hypr_publish_minimized(HeliosMpris *hm, gboolean minimized) {
    if (hm->hypr_minimized_known && hm->hypr_minimized == minimized) {
        return;
    }
    hm->hypr_minimized_known = TRUE;
    hm->hypr_minimized = minimized;
    const char *val = minimized ? "yes" : "no";
    mpv_set_property_async(hm->mpv, 0, "user-data/helios/hypr-minimized",
                           MPV_FORMAT_STRING, &val);
}

static void hypr_query_self_window(HeliosMpris *hm) {
    if (!hm->hypr_cmd_sock || hm->shutting_down) {
        return;
    }

    GSocketClient *client = g_socket_client_new();
    g_socket_client_set_timeout(client, 1);
    GSocketAddress *sock_addr = g_unix_socket_address_new(hm->hypr_cmd_sock);
    GSocketConnection *conn = g_socket_client_connect(
        client, G_SOCKET_CONNECTABLE(sock_addr), hm->hypr_cancel, NULL);
    if (!conn) {
        g_object_unref(sock_addr);
        g_object_unref(client);
        return;
    }

    GOutputStream *out = g_io_stream_get_output_stream(G_IO_STREAM(conn));
    GInputStream *in = g_io_stream_get_input_stream(G_IO_STREAM(conn));
    GString *resp = g_string_new(NULL);

    gsize written = 0;
    if (g_output_stream_write_all(out, "clients", 7, &written, hm->hypr_cancel, NULL) &&
        written == 7) {
        gchar buf[4096];
        const gsize max_bytes = 2 * 1024 * 1024;
        while (resp->len < max_bytes) {
            gssize n = g_input_stream_read(in, buf, sizeof(buf), hm->hypr_cancel, NULL);
            if (n <= 0) {
                break;
            }
            g_string_append_len(resp, buf, n);
        }
    }

    gint64 self_pid = (gint64)getpid();
    gchar block_addr[64] = {0};
    gboolean block_minimized = FALSE;
    gchar *cursor = resp->str;

    while (cursor && *cursor) {
        gchar *nl = strchr(cursor, '\n');
        if (nl) {
            *nl = '\0';
        }
        gsize len = strlen(cursor);
        if (len > 0 && cursor[len - 1] == '\r') {
            cursor[len - 1] = '\0';
        }

        if (g_str_has_prefix(cursor, "Window ")) {
            const gchar *start = cursor + 7;
            const gchar *arrow = strstr(start, " ->");
            gsize addr_len = arrow ? (gsize)(arrow - start) : strcspn(start, " \t");
            if (addr_len > 0 && addr_len < sizeof(block_addr)) {
                memcpy(block_addr, start, addr_len);
                block_addr[addr_len] = '\0';
            } else {
                block_addr[0] = '\0';
            }
            block_minimized = FALSE;
        } else if (g_str_has_prefix(cursor, "\tworkspace: ")) {
            block_minimized = (strstr(cursor, "(special:minimized)") != NULL);
        } else if (g_str_has_prefix(cursor, "\tpid: ")) {
            gint64 pid_val = g_ascii_strtoll(cursor + 6, NULL, 10);
            if (pid_val == self_pid && block_addr[0] != '\0') {
                const gchar *clean_addr = strip_hex_prefix(block_addr);
                g_free(hm->hypr_window_addr);
                hm->hypr_window_addr = g_strdup(clean_addr);
                hypr_publish_minimized(hm, block_minimized);
                break;
            }
        }

        cursor = nl ? (nl + 1) : NULL;
    }

    g_string_free(resp, TRUE);
    g_object_unref(conn);
    g_object_unref(sock_addr);
    g_object_unref(client);
}

static void hypr_handle_event_line(HeliosMpris *hm, const gchar *line) {
    if (!line || hm->shutting_down) {
        return;
    }

    if (g_str_has_prefix(line, "movewindowv2>>")) {
        const gchar *payload = line + strlen("movewindowv2>>");
        const gchar *comma1 = strchr(payload, ',');
        const gchar *comma2 = comma1 ? strchr(comma1 + 1, ',') : NULL;
        if (!comma1 || !comma2) {
            return;
        }
        gchar *raw_addr = g_strndup(payload, (gsize)(comma1 - payload));
        const gchar *clean_addr = strip_hex_prefix(raw_addr);
        const gchar *ws_name = comma2 + 1;

        if (!hm->hypr_window_addr) {
            hypr_query_self_window(hm);
        } else if (g_ascii_strcasecmp(clean_addr, hm->hypr_window_addr) == 0) {
            hypr_publish_minimized(hm, g_strcmp0(ws_name, "special:minimized") == 0);
        }
        g_free(raw_addr);
    } else if (g_str_has_prefix(line, "openwindow>>")) {
        if (!hm->hypr_window_addr && strstr(line, ",helios,") != NULL) {
            hypr_query_self_window(hm);
        }
    } else if (g_str_has_prefix(line, "closewindow>>")) {
        const gchar *clean_addr = strip_hex_prefix(line + strlen("closewindow>>"));
        if (hm->hypr_window_addr &&
            g_ascii_strcasecmp(clean_addr, hm->hypr_window_addr) == 0) {
            g_clear_pointer(&hm->hypr_window_addr, g_free);
        }
    }
}

static void on_hypr_event_line(GObject *source, GAsyncResult *res, gpointer user_data) {
    HeliosMpris *hm = (HeliosMpris *)user_data;
    GError *err = NULL;
    gsize len = 0;
    gchar *line = g_data_input_stream_read_line_finish(
        G_DATA_INPUT_STREAM(source), res, &len, &err);
    g_clear_error(&err);

    if (hm->shutting_down || !line) {
        g_free(line);
        return;
    }

    hypr_handle_event_line(hm, line);
    g_free(line);

    if (!hm->shutting_down && hm->hypr_stream) {
        g_data_input_stream_read_line_async(
            hm->hypr_stream, G_PRIORITY_DEFAULT, hm->hypr_cancel,
            on_hypr_event_line, hm);
    }
}

static void hypr_watcher_start(HeliosMpris *hm) {
    const gchar *runtime_dir = g_getenv("XDG_RUNTIME_DIR");
    const gchar *hypr_sig = g_getenv("HYPRLAND_INSTANCE_SIGNATURE");
    if (!runtime_dir || !*runtime_dir || !hypr_sig || !*hypr_sig) {
        return;
    }

    hm->hypr_cmd_sock = g_strdup_printf("%s/hypr/%s/.socket.sock", runtime_dir, hypr_sig);
    hm->hypr_ev_sock = g_strdup_printf("%s/hypr/%s/.socket2.sock", runtime_dir, hypr_sig);
    hm->hypr_cancel = g_cancellable_new();

    GSocketClient *client = g_socket_client_new();
    GSocketAddress *sock_addr = g_unix_socket_address_new(hm->hypr_ev_sock);
    hm->hypr_conn = g_socket_client_connect(
        client, G_SOCKET_CONNECTABLE(sock_addr), hm->hypr_cancel, NULL);
    g_object_unref(sock_addr);
    g_object_unref(client);

    if (!hm->hypr_conn) {
        return;
    }

    GInputStream *in = g_io_stream_get_input_stream(G_IO_STREAM(hm->hypr_conn));
    hm->hypr_stream = g_data_input_stream_new(in);
    g_data_input_stream_set_newline_type(hm->hypr_stream, G_DATA_STREAM_NEWLINE_TYPE_ANY);

    hypr_query_self_window(hm);

    g_data_input_stream_read_line_async(
        hm->hypr_stream, G_PRIORITY_DEFAULT, hm->hypr_cancel,
        on_hypr_event_line, hm);
}

static void hypr_watcher_cleanup(HeliosMpris *hm) {
    g_clear_object(&hm->hypr_stream);
    g_clear_object(&hm->hypr_conn);
    g_clear_object(&hm->hypr_cancel);
    g_clear_pointer(&hm->hypr_cmd_sock, g_free);
    g_clear_pointer(&hm->hypr_ev_sock, g_free);
    g_clear_pointer(&hm->hypr_window_addr, g_free);
}

static void run_headless_shutdown_loop(mpv_handle *mpv) {
    for (;;) {
        mpv_event *ev = mpv_wait_event(mpv, -1.0);
        if (!ev || ev->event_id == MPV_EVENT_SHUTDOWN) {
            break;
        }
    }
}

__attribute__((visibility("default")))
int mpv_open_cplugin(mpv_handle *mpv) {
    if (!mpv) {
        return -1;
    }

    HeliosMpris *hm = g_new0(HeliosMpris, 1);
    hm->mpv = mpv;
    hm->rate = 1.0;
    hm->volume = 1.0;
    hm->track_counter = 1;
    hm->track_id = g_strdup(NOTRACK_PATH);

    hm->ctx = g_main_context_new();
    g_main_context_push_thread_default(hm->ctx);
    hm->loop = g_main_loop_new(hm->ctx, FALSE);

    GError *err = NULL;
    hm->conn = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &err);
    if (!hm->conn) {
        g_clear_error(&err);
        g_main_loop_unref(hm->loop);
        g_main_context_pop_thread_default(hm->ctx);
        g_main_context_unref(hm->ctx);
        g_free(hm->track_id);
        g_free(hm);
        run_headless_shutdown_loop(mpv);
        return 0;
    }

    hm->introspection = g_dbus_node_info_new_for_xml(MPRIS_INTROSPECTION_XML, &err);
    if (!hm->introspection) {
        g_clear_error(&err);
        g_object_unref(hm->conn);
        g_main_loop_unref(hm->loop);
        g_main_context_pop_thread_default(hm->ctx);
        g_main_context_unref(hm->ctx);
        g_free(hm->track_id);
        g_free(hm);
        run_headless_shutdown_loop(mpv);
        return 0;
    }

    GDBusInterfaceInfo *root_info =
        g_dbus_node_info_lookup_interface(hm->introspection, MPRIS_ROOT_IFACE);
    GDBusInterfaceInfo *player_info =
        g_dbus_node_info_lookup_interface(hm->introspection, MPRIS_PLAYER_IFACE);

    hm->root_reg_id = g_dbus_connection_register_object(
        hm->conn, MPRIS_OBJECT_PATH, root_info, &ROOT_VTABLE, hm, NULL, &err);
    if (hm->root_reg_id == 0) {
        g_clear_error(&err);
    }

    hm->player_reg_id = g_dbus_connection_register_object(
        hm->conn, MPRIS_OBJECT_PATH, player_info, &PLAYER_VTABLE, hm, NULL, &err);
    if (hm->player_reg_id == 0) {
        g_clear_error(&err);
    }

    gchar *bus_name = g_strdup_printf("%s%ld", HELIOS_BUS_PREFIX, (long)getpid());
    hm->bus_owner_id = g_bus_own_name_on_connection(
        hm->conn, bus_name, G_BUS_NAME_OWNER_FLAGS_NONE, NULL, NULL, NULL, NULL);
    g_free(bus_name);

    setup_mpv_observations(hm);
    mpv_set_wakeup_callback(hm->mpv, mpv_wakeup_cb, hm);
    g_main_context_invoke(hm->ctx, on_mpv_events, hm);
    hypr_watcher_start(hm);

    g_main_loop_run(hm->loop);

    mpv_set_wakeup_callback(hm->mpv, NULL, NULL);
    hm->shutting_down = TRUE;
    if (hm->hypr_cancel) {
        g_cancellable_cancel(hm->hypr_cancel);
    }
    while (g_main_context_iteration(hm->ctx, FALSE)) {
    }
    hypr_watcher_cleanup(hm);

    if (hm->bus_owner_id != 0) {
        g_bus_unown_name(hm->bus_owner_id);
        hm->bus_owner_id = 0;
    }
    if (hm->player_reg_id != 0) {
        g_dbus_connection_unregister_object(hm->conn, hm->player_reg_id);
        hm->player_reg_id = 0;
    }
    if (hm->root_reg_id != 0) {
        g_dbus_connection_unregister_object(hm->conn, hm->root_reg_id);
        hm->root_reg_id = 0;
    }

    g_dbus_connection_flush_sync(hm->conn, NULL, NULL);
    g_object_unref(hm->conn);
    g_dbus_node_info_unref(hm->introspection);

    g_main_loop_unref(hm->loop);
    g_main_context_pop_thread_default(hm->ctx);
    g_main_context_unref(hm->ctx);

    g_free(hm->track_id);
    g_free(hm->media_title);
    g_free(hm->filename);
    g_free(hm->path);
    g_free(hm->artist);
    g_free(hm->album);
    g_free(hm);

    return 0;
}
