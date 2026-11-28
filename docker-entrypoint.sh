#!/bin/sh
# Headwind MDM 7.x entrypoint
# Reproduces the steps of the official hmdm_install.sh inside a container
HMDM_DIR=/opt/hmdm
TEMPLATE_DIR=$HMDM_DIR/templates
TOMCAT_DIR=/usr/local/tomcat
BASE_DIR=$TOMCAT_DIR/work
CACHE_DIR=$BASE_DIR/cache
DIST_DIR=/tmp/hmdm-dist
INSTALL_FLAG_FILE=$BASE_DIR/hmdm_install_flag
DEPLOYED_MARKER=$BASE_DIR/.hmdm_deployed_war
DB_INIT_MARKER=$BASE_DIR/.hmdm_db_initialized
PASSWORD=123456

export CATALINA_PID=/tmp/catalina.pid

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

# Escape a value for the replacement part of sed "s|...|...|"
esc() {
    printf '%s' "$1" | sed 's/[|&\\]/\\&/g'
}

# Graceful stop of a Tomcat started with "catalina.sh start"
# (the shutdown port may not be open yet, so use the PID)
stop_tomcat() {
    PID=$(cat "$CATALINA_PID" 2>/dev/null)
    if [ -n "$PID" ] && kill "$PID" 2>/dev/null; then
        i=0
        while kill -0 "$PID" 2>/dev/null; do
            i=$((i + 1))
            [ $i -gt 60 ] && { kill -9 "$PID" 2>/dev/null; break; }
            sleep 1
        done
    fi
    rm -f "$CATALINA_PID"
}

psql_hmdm() {
    PGPASSWORD="$SQL_PASS" psql -h "$SQL_HOST" -p "$SQL_PORT" -U "$SQL_USER" -d "$SQL_BASE" "$@"
}

for DIR in cache files plugins logs; do
    [ -d "$BASE_DIR/$DIR" ] || mkdir -p "$BASE_DIR/$DIR"
done

if [ ! -z "$LOCAL_IP" ]; then
    EXISTS=`grep $BASE_DOMAIN /etc/hosts`
    if [ -z "$EXISTS" ] || [ "$FORCE_RECONFIGURE" = "true" ]; then
        grep -v $BASE_DOMAIN /etc/hosts > /etc/hosts~
        cp /etc/hosts~ /etc/hosts
        echo "$LOCAL_IP $BASE_DOMAIN" >> /etc/hosts
        rm -f /etc/hosts~
    fi
fi

# Public URL of the web panel (default ports are omitted)
BASE_PATH=""
if [ -z "$EXTERNAL_PORT" ] \
   || { [ "$PROTOCOL" = "https" ] && [ "$EXTERNAL_PORT" = "443" ]; } \
   || { [ "$PROTOCOL" = "http" ] && [ "$EXTERNAL_PORT" = "80" ]; }; then
    BASE_HOST="$BASE_DOMAIN"
else
    BASE_HOST="$BASE_DOMAIN:$EXTERNAL_PORT"
fi
BASE_URL="$PROTOCOL://$BASE_HOST$BASE_PATH"

# ---------------------------------------------------------------------------
# Installer package: WAR + shared libraries
# ---------------------------------------------------------------------------
HMDM_ZIP="$(basename -- "$HMDM_INSTALL_URL")"
if [ ! -s "$CACHE_DIR/$HMDM_ZIP" ]; then
    echo "Downloading $HMDM_INSTALL_URL..."
    wget $DOWNLOAD_CREDENTIALS "$HMDM_INSTALL_URL" -O "$CACHE_DIR/$HMDM_ZIP.part" \
        && mv "$CACHE_DIR/$HMDM_ZIP.part" "$CACHE_DIR/$HMDM_ZIP" \
        || { rm -f "$CACHE_DIR/$HMDM_ZIP.part"; fail "failed to download $HMDM_INSTALL_URL"; }
fi

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
# unzip if available, otherwise the JDK "jar" tool (always in the image)
if command -v unzip > /dev/null 2>&1; then
    unzip -q "$CACHE_DIR/$HMDM_ZIP" -d "$DIST_DIR"
else
    (cd "$DIST_DIR" && jar xf "$CACHE_DIR/$HMDM_ZIP")
fi \
    || { rm -f "$CACHE_DIR/$HMDM_ZIP"; fail "$HMDM_ZIP is corrupted and was removed from the cache, restart the container"; }

HMDM_PKG_DIR=$(dirname "$(find "$DIST_DIR" -name hmdm_install.sh | head -n1)")
HMDM_WAR=$(ls "$HMDM_PKG_DIR"/hmdm*.war 2>/dev/null | tail -n1)
[ -f "$HMDM_WAR" ] || fail "no hmdm*.war found in $HMDM_ZIP"
[ -d "$HMDM_PKG_DIR/lib" ] || fail "no lib/ directory found in $HMDM_ZIP"

# Since 7.x most libraries are NOT inside the WAR: they must be in Tomcat's lib.
# /usr/local/tomcat/lib is not a volume, so this is done on every start.
echo "Copying shared libraries to $TOMCAT_DIR/lib..."
cp "$HMDM_PKG_DIR"/lib/*.jar "$TOMCAT_DIR/lib/" || fail "failed to copy the shared libraries"

# Deploy the WAR if missing, forced, or if the package version changed
WAR_NAME=$(basename "$HMDM_WAR")
REDEPLOY=false
if [ ! -f "$TOMCAT_DIR/webapps/ROOT.war" ] || [ "$FORCE_RECONFIGURE" = "true" ] \
   || [ "$(cat "$DEPLOYED_MARKER" 2>/dev/null)" != "$WAR_NAME" ]; then
    echo "Deploying $WAR_NAME..."
    rm -rf "$TOMCAT_DIR/webapps/ROOT" "$TOMCAT_DIR/webapps/ROOT.war"
    cp "$HMDM_WAR" "$TOMCAT_DIR/webapps/ROOT.war"
    chmod 644 "$TOMCAT_DIR/webapps/ROOT.war"
    echo "$WAR_NAME" > "$DEPLOYED_MARKER"
    REDEPLOY=true
fi

# Updates downloaded from the web panel (admin - Check for updates)
$HMDM_DIR/update-web-app-docker.sh

# ---------------------------------------------------------------------------
# Configuration files
# ---------------------------------------------------------------------------
if [ ! -f "$BASE_DIR/log4j-hmdm.xml" ] || [ "$FORCE_RECONFIGURE" = "true" ]; then
    sed "s|_BASE_DIRECTORY_|$(esc "$BASE_DIR")|g" $TEMPLATE_DIR/conf/log4j_template.xml > "$BASE_DIR/log4j-hmdm.xml"
fi

if [ "$FORCE_RECONFIGURE" = "true" ]; then
    rm -rf "$BASE_DIR/emails"
fi
mkdir -p "$BASE_DIR/emails"
# Only add missing templates, keep customized ones
cp -r --update=none $TEMPLATE_DIR/emails/. "$BASE_DIR/emails/"

mkdir -p $TOMCAT_DIR/conf/Catalina/localhost
CONTEXT_FILE=$TOMCAT_DIR/conf/Catalina/localhost/ROOT.xml
if [ ! -f "$CONTEXT_FILE" ] || [ "$FORCE_RECONFIGURE" = "true" ] || [ "$REDEPLOY" = "true" ]; then
    sed "s|_SQL_HOST_|$(esc "$SQL_HOST")|g; \
         s|_SQL_PORT_|$(esc "$SQL_PORT")|g; \
         s|_SQL_BASE_|$(esc "$SQL_BASE")|g; \
         s|_SQL_USER_|$(esc "$SQL_USER")|g; \
         s|_SQL_PASS_|$(esc "$SQL_PASS")|g; \
         s|_BASE_DIRECTORY_|$(esc "$BASE_DIR")|g; \
         s|_PROTOCOL_|$(esc "$PROTOCOL")|g; \
         s|_BASE_HOST_|$(esc "$BASE_HOST")|g; \
         s|_BASE_DOMAIN_|$(esc "$BASE_DOMAIN")|g; \
         s|_BASE_PATH_|$(esc "$BASE_PATH")|g; \
         s|_INSTALL_FLAG_|$(esc "$INSTALL_FLAG_FILE")|g; \
         s|_SHARED_SECRET_|$(esc "$SHARED_SECRET")|g; \
         s|_MQTT_SERVER_URI_|$(esc "$MQTT_SERVER_URI")|g; \
         s|_SMTP_HOST_|$(esc "$SMTP_HOST")|g; \
         s|_SMTP_PORT_|$(esc "$SMTP_PORT")|g; \
         s|_SMTP_SSL_|$(esc "$SMTP_SSL")|g; \
         s|_SMTP_STARTTLS_|$(esc "$SMTP_STARTTLS")|g; \
         s|_SMTP_USERNAME_|$(esc "$SMTP_USERNAME")|g; \
         s|_SMTP_PASSWORD_|$(esc "$SMTP_PASSWORD")|g; \
         s|_SMTP_FROM_|$(esc "$SMTP_FROM")|g;" \
        $TEMPLATE_DIR/conf/context_template.xml > "$CONTEXT_FILE"
fi

# ---------------------------------------------------------------------------
# HTTPS: jks is always created from the certificates
# ---------------------------------------------------------------------------
if [ "$PROTOCOL" = "https" ]; then
    if [ "$HTTPS_LETSENCRYPT" = "true" ]; then
        HTTPS_CERT_PATH=/etc/letsencrypt/live/$BASE_DOMAIN
        echo "Looking for SSL keys in $HTTPS_CERT_PATH..."
        # If started by docker-compose, let's wait until certbot completes
        until [ -f $HTTPS_CERT_PATH/$HTTPS_PRIVKEY ]; do
            echo "Keys not found, waiting..."
            sleep 5
        done
    fi
    rm -f $TOMCAT_DIR/ssl/hmdm.jks
    if [ "$HTTPS_SELF_SIGNED" = "true" ]; then
        keytool -genkey -keyalg RSA -noprompt -alias tomcat -dname "CN=localhost, OU=NA, O=NA, L=NA, S=NA, C=NA" -keystore $TOMCAT_DIR/ssl/hmdm.jks -validity 9999 -storepass $PASSWORD -keypass $PASSWORD
    else
        openssl pkcs12 -export -out $TOMCAT_DIR/ssl/hmdm.p12 -inkey $HTTPS_CERT_PATH/$HTTPS_PRIVKEY -in $HTTPS_CERT_PATH/$HTTPS_CERT -certfile $HTTPS_CERT_PATH/$HTTPS_FULLCHAIN -password pass:$PASSWORD
        keytool -importkeystore -destkeystore $TOMCAT_DIR/ssl/hmdm.jks -srckeystore $TOMCAT_DIR/ssl/hmdm.p12 -srcstoretype PKCS12 -srcstorepass $PASSWORD -deststorepass $PASSWORD -noprompt
    fi
fi

# Waiting for the database
until psql_hmdm -c '\q' 2>/dev/null; do
    echo "Waiting for the PostgreSQL database..."
    sleep 5
done

# Avoid delays due to an issue with a random number
sed -i "s|securerandom.source=file:/dev/random|securerandom.source=file:/dev/urandom|g" /opt/java/openjdk/conf/security/java.security

# ---------------------------------------------------------------------------
# First installation: the web app creates the schema at its first start,
# then the initial data is loaded (same order as hmdm_install.sh)
# ---------------------------------------------------------------------------
if [ ! -f "$DB_INIT_MARKER" ] \
   && [ "$(psql_hmdm -tAc 'SELECT 1 FROM applicationversions WHERE id=10045' 2>/dev/null)" = "1" ]; then
    # Database initialized by a previous container (5.x included)
    echo "Database already initialized"
    touch "$DB_INIT_MARKER"
fi

if [ ! -f "$DB_INIT_MARKER" ]; then
    echo "First start: creating the database schema..."
    rm -f "$INSTALL_FLAG_FILE"
    catalina.sh start

    i=0
    until [ -f "$INSTALL_FLAG_FILE" ]; do
        i=$((i + 1))
        if [ $i -gt 300 ]; then
            tail -n 100 $TOMCAT_DIR/logs/catalina.out
            stop_tomcat
            fail "Headwind MDM did not start within 300 seconds"
        fi
        sleep 1
    done
    if [ "$(cat "$INSTALL_FLAG_FILE")" != "OK" ]; then
        tail -n 100 $TOMCAT_DIR/logs/catalina.out
        stop_tomcat
        fail "failed to deploy Headwind MDM, see $TOMCAT_DIR/logs/catalina.out"
    fi

    echo "Initializing the database..."
    if [ "$INSTALL_LANGUAGE" != "ru" ]; then
        INSTALL_LANGUAGE=en
    fi
    CLIENT_APK="hmdm-$CLIENT_VERSION-$CLIENT_VARIANT.apk"
    sed "s|_HMDM_BASE_|$(esc "$BASE_DIR")|g; \
         s|_HMDM_VERSION_|$(esc "$CLIENT_VERSION")|g; \
         s|_HMDM_APK_|$(esc "$CLIENT_APK")|g; \
         s|_ADMIN_EMAIL_|$(esc "$ADMIN_EMAIL")|g;" \
        $TEMPLATE_DIR/sql/hmdm_init.$INSTALL_LANGUAGE.sql > /tmp/hmdm_init.sql
    # Single transaction: nothing is applied if a statement fails
    if ! psql_hmdm -q -1 -v ON_ERROR_STOP=1 -f /tmp/hmdm_init.sql > /dev/null; then
        stop_tomcat
        fail "failed to execute the initialization SQL script"
    fi
    rm -f /tmp/hmdm_init.sql

    # Move the required APKs from h-mdm.com to this server
    echo "Downloading the APK files..."
    cd "$BASE_DIR/files"
    for FILE in $(psql_hmdm -tAc "SELECT url FROM applicationversions WHERE url LIKE 'https://h-mdm.com/%'"); do
        FILENAME=$(basename "$FILE")
        if [ -s "$FILENAME" ] || wget -q "$FILE" -O "$FILENAME"; then
            psql_hmdm -q -c "UPDATE applicationversions SET url=REPLACE(url, 'https://h-mdm.com', '$BASE_URL') WHERE url='$FILE'"
        else
            rm -f "$FILENAME"
            echo "WARNING: failed to download $FILE, the URL is left unchanged"
        fi
    done
    cd /

    touch "$DB_INIT_MARKER"

    # Restart Tomcat to initialize plugins properly
    echo "Restarting Tomcat..."
    stop_tomcat
fi

rm -f "$INSTALL_FLAG_FILE"
exec catalina.sh run
