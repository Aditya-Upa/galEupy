#!/bin/bash
set -e

# ================================
# Load NVM and Setup Node v18
# ================================
export NVM_DIR="$HOME/.nvm"

# Install system dependencies for NVM and Node
sudo apt-get update
sudo apt-get install -y --no-install-recommends curl git build-essential

# Install NVM if missing
if [ ! -s "${NVM_DIR}/nvm.sh" ]; then
    echo "Installing NVM..."
    curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.5/install.sh | bash
    # Source NVM immediately
    [ -s "${NVM_DIR}/nvm.sh" ] && \. "${NVM_DIR}/nvm.sh"
fi

# Load NVM
[ -s "${NVM_DIR}/nvm.sh" ] && \. "${NVM_DIR}/nvm.sh"

# Install specific Node version
LTS_VERSION="18.20.6"
if ! nvm list "${LTS_VERSION}" >/dev/null 2>&1; then
    echo "Installing Node ${LTS_VERSION}..."
    nvm install "${LTS_VERSION}"
fi
nvm use "${LTS_VERSION}" --silent

# Verify Node/npm versions
echo "Node version: $(node --version)"
echo "npm version: $(npm --version)"

# ================================
# Setup Web Application Variables
# ================================

# 1. Prompt for user input and set variables
read -p "Enter the directory where the web application should be cloned (default: current working directory): " CUSTOM_PATH
CUSTOM_PATH=${CUSTOM_PATH:-$(pwd)}

REPO_URL="https://github.com/computational-genomics-lab/P_melonis_web_app"
CLONE_DIR="$CUSTOM_PATH/galEupy_webApplication"
WEB_INI_PATH="$(pwd)/web.ini"
DATABASE_INI_PATH="$(pwd)/database.ini"

# The repository holds one portal per folder (oomycetes/, melonis/, apiospora/).
# The installer sets up one of them; melonis/ is the general-purpose template.
# Choose another with:  PORTAL=oomycetes bash modify_nextjs_app.sh
PORTAL="${PORTAL:-melonis}"

# 2. Clone the repository (if not already cloned)
if [ ! -d "$CLONE_DIR" ]; then
    echo "Cloning repository into $CLONE_DIR ..."
    git clone "$REPO_URL" "$CLONE_DIR"
fi

# The app lives in the portal's folder. Older checkouts kept a single app at the
# top level of the repository; use that if the folder isn't there.
if [ -f "$CLONE_DIR/$PORTAL/package.json" ]; then
    APP_DIR="$CLONE_DIR/$PORTAL"
elif [ -f "$CLONE_DIR/package.json" ]; then
    APP_DIR="$CLONE_DIR"
    echo "Note: $CLONE_DIR has the app at its top level (older layout); using it as is."
else
    echo "No web application found in $CLONE_DIR (looked for $PORTAL/package.json)."
    exit 1
fi
echo "Setting up the web application in $APP_DIR"

# 3. Check for required configuration files
if [ ! -f "$WEB_INI_PATH" ] || [ ! -f "$DATABASE_INI_PATH" ]; then
    echo "Required configuration files (web.ini and/or database.ini) missing."
    exit 1
fi

# ================================
# Parse Configuration Files
# ================================

# Function to parse INI files: "key : value" or "key = value". The value is
# everything after the first ":" or "=", so passwords may contain either.
# With a third argument, a trailing " # comment" is removed (web.ini only:
# database passwords may contain "#").
parse_ini_file() {
    local file="$1"
    local key="$2"
    local strip_comments="${3:-}"
    awk -v key="$key" -v strip="$strip_comments" '
        BEGIN { value = ""; }
        /^[[:space:]]*[#;]/ { next }
        {
            pos = match($0, /[:=]/);
            if (!pos) next;
            k = substr($0, 1, pos - 1);
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k);
            if (k != key) next;
            v = substr($0, pos + 1);
            if (strip != "") sub(/[[:space:]]+#.*$/, "", v);
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v);
            value = v;
        }
        END { print value; }
    ' "$file"
}

# Extract configuration from web.ini
PORT=$(parse_ini_file "$WEB_INI_PATH" "PORT" strip)
IP_ADDRESS=$(parse_ini_file "$WEB_INI_PATH" "IP_ADDRESS" strip)
# Optional: the name shown in the site header and home page, e.g. "Pythium".
SITE_NAME=$(parse_ini_file "$WEB_INI_PATH" "SITE_NAME" strip)
if [ -z "$PORT" ] || [ -z "$IP_ADDRESS" ]; then
    echo "Web configuration missing (PORT or IP_ADDRESS)."
    exit 1
fi
if ! [[ "$PORT" =~ ^[0-9]+$ ]]; then
    echo "PORT in web.ini must be a number (got '$PORT')."
    exit 1
fi

# Extract database credentials from database.ini
DB_USER=$(parse_ini_file "$DATABASE_INI_PATH" "db_username")
DB_PASSWORD=$(parse_ini_file "$DATABASE_INI_PATH" "db_password")
DB_HOST=$(parse_ini_file "$DATABASE_INI_PATH" "host")
DB_NAME=$(parse_ini_file "$DATABASE_INI_PATH" "db_name")
if [[ -z "$DB_USER" || -z "$DB_PASSWORD" || -z "$DB_HOST" || -z "$DB_NAME" ]]; then
    echo "Database configuration missing."
    exit 1
fi

# ================================
# Update Application Configuration Files
# ================================

# 4. Database settings go to .env.local (read by the app at start-up, ignored
#    by git), so the app's own pages/api/database.js stays as it is.
#    Values are single-quoted and "$" is escaped, so passwords keep "#", "$",
#    quotes and spaces as written.
env_value() {
    printf "'%s'" "$(printf '%s' "$1" | sed 's/\$/\\$/g')"
}
ENV_FILE="$APP_DIR/.env.local"
(
    umask 077
    {
        echo "# Written by galEupy's modify_nextjs_app.sh"
        echo "DB_HOST=$(env_value "$DB_HOST")"
        echo "DB_USER=$(env_value "$DB_USER")"
        echo "DB_PASSWORD=$(env_value "$DB_PASSWORD")"
        echo "DB_NAME=$(env_value "$DB_NAME")"
    } > "$ENV_FILE"
)
echo "Database settings written to $ENV_FILE"

# 5. PM2 runs the production server on PORT, restarting it with a back-off if it
#    crashes. (Running "npm run dev" under PM2 restarts in a loop when the port
#    is still held.) This file is local to the install; the app's own
#    ecosystem.config.js is left unchanged.
PM2_NAME="galeupy-${PORTAL}-${PORT}"
PM2_CONFIG="$APP_DIR/galeupy.pm2.config.js"
cat > "$PM2_CONFIG" <<EOL
// Written by galEupy's modify_nextjs_app.sh. Start with:
//   pm2 startOrReload galeupy.pm2.config.js && pm2 save
const path = require('path');

module.exports = {
  apps: [
    {
      name: '$PM2_NAME',
      cwd: __dirname,
      script: path.join(__dirname, 'node_modules', 'next', 'dist', 'bin', 'next'),
      args: 'start -p $PORT',
      exec_mode: 'fork',
      instances: 1,
      env: { NODE_ENV: 'production', NEXT_DIST_DIR: '.next-prod', NEXT_TELEMETRY_DISABLED: '1' },
      autorestart: true,
      exp_backoff_restart_delay: 2000,
      min_uptime: '60s',
      max_restarts: 20,
      kill_timeout: 10000,
      max_memory_restart: '2G',
      time: true,
    },
  ],
};
EOL

# 6. Site name (optional): SITE_NAME in web.ini sets the name in the header,
#    the home page heading and its introduction.
if [ -n "$SITE_NAME" ] && [ -f "$APP_DIR/site.config.js" ]; then
    SITE_NAME="$SITE_NAME" node -e '
        const name = process.env.SITE_NAME;
        const esc = (t) => t.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
        const site = {
            name,
            nameIsTaxon: false,
            title: esc(name) + " genomes",
            lede: "Genome assemblies and annotation of " + esc(name) + ". Download a strain\u2019s files, or search its annotation from Query.",
        };
        require("fs").writeFileSync(process.argv[1],
            "// What differs between the EumicrobeDB sites built from this code.\n" +
            "// Written by galEupy\x27s modify_nextjs_app.sh from SITE_NAME in web.ini.\n" +
            "const site = " + JSON.stringify(site, null, 2) + ";\n\nexport default site;\n");
    ' "$APP_DIR/site.config.js"
    echo "Site name set to: $SITE_NAME"
fi

# ================================
# Install Dependencies and System Packages
# ================================

# Function to install system packages using the appropriate package manager

# ================================
# Enhanced System Package Installation
# ================================
install_system_packages() {
    echo "Installing required system packages..."
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        git \
        tabix \
        genometools \
        samtools \
        ncbi-blast+ \
        ncbi-blast+-legacy \
        emboss \
        perl \
        python3 \
        python3-pip \
        libssl-dev \
        libbz2-dev \
        zlib1g-dev \
        libncurses5-dev \
        libncursesw5-dev \
        liblzma-dev
}

# Install system packages
install_system_packages

# Install global npm packages required by the application using the NVM-managed Node
npm install -g --force \
    @jbrowse/cli@3.0.0 \
    pm2

# ================================
# Prepare Application Data
# ================================

# Generate index files and move them to public directory
bash index_files.sh
mkdir -p "$APP_DIR/public"
cp -r genomes "$APP_DIR/public/"

# Prepare JBrowse2 configuration:
# Remove old configuration file if it exists and generate a new one.
rm -f "$APP_DIR/pages/components/visualization/config.json"


#===================================
#Make config file for galEupy web app
#====================================


for file in "$APP_DIR"/public/genomes/*.fna ; do
        b=$(basename "$file" .fna)
        echo "$file, $b"
        jbrowse add-assembly "$file" --load inPlace
        jbrowse add-track "$APP_DIR/public/genomes/$b.gff3.gz" --load inPlace --assemblyNames "$b.fna"
         #UNCOMMENT IF U HAVE RXLR FILES
        #jbrowse add-track "$APP_DIR/public/genomes/${b}_rxlr.bw" --load inPlace --assemblyNames "$b.fna"

done

ESCAPED_APP_DIR=$(printf '%s\n' "$APP_DIR" | sed 's/[\/&|]/\\&/g')
#this is done to handle the special characters in $APP_DIR for sed

# Remove "$APP_DIR/public" string from config.json
sed -i "s|${ESCAPED_APP_DIR}/public||g" config.json


mv config.json "$APP_DIR/pages/components/visualization/"


#=====================================
# BLAST Data Generation
#=====================================
# (The home page builds its genome table from the database and the genomes'
# FASTA indexes, so index.js is no longer edited here.)

# Create BLAST_DATA directory (if it doesn't already exist)
BLAST_DATA_DIR="$APP_DIR/pages/components/BLAST_DATA/BLASTN_DATA"
mkdir -p "$BLAST_DATA_DIR"

# Change directory to where the .fna files reside
cd "$APP_DIR/public/genomes"

# Process each .fna file
for file in *.fna; do
    # Extract the header from the file (first header line)
    header=$(grep '^>' "$file" | head -n 1)
    if [ -z "$header" ]; then
        continue
    fi

    # Extract organism name (assumes the second and third fields in the header)
    # Example header: ">gi|123456|ref|NC_000001.1| Escherichia coli strain K12"
    organism_name=$(echo "$header" | awk -F' ' '/>/{print $2, $3}')

    # Split organism_name into genus and species (assumes first two words)
    genus=$(echo "$organism_name" | awk '{print $1}')
    species=$(echo "$organism_name" | awk '{print $2}')

    # Extract strain name. If "strain" exists in the header, use that; otherwise, use the fourth field.
    if echo "$header" | grep -q "strain"; then
        strain_name=$(echo "$header" | awk -F'strain ' '{print $2}' | awk '{print $1}')
    else
        strain_name=$(echo "$header" | awk '{print $4}')
    fi

    # Construct the BLAST database prefix:
    # first two characters of genus, first two characters of species, underscore, strain name, "_v1"
    blast_prefix="$(echo "$genus" | cut -c1-3)$(echo "$species" | cut -c1-2)_${strain_name}_v1"
    echo "Processing $file -> generating BLAST database with prefix $blast_prefix in $BLAST_DATA_DIR"

    # Generate BLAST database using formatdb (or use makeblastdb if using BLAST+)
    formatdb -i "$file" -p F -o T -n "$BLAST_DATA_DIR/$blast_prefix"
done


# ================================
# Launch Next.js Application
# ================================

cd "$APP_DIR"
npm install
NEXT_DIST_DIR=.next-prod NEXT_TELEMETRY_DISABLED=1 npx next build
pm2 startOrReload "$PM2_CONFIG"
pm2 save

echo
echo "The web application is running under PM2 as '$PM2_NAME': http://$IP_ADDRESS:$PORT"
echo "  status and logs:     pm2 status; pm2 logs $PM2_NAME"
echo "  after code changes:  cd $APP_DIR && NEXT_DIST_DIR=.next-prod npx next build && pm2 reload $PM2_NAME"
echo "  start on boot:       pm2 startup   (prints a command to run once with sudo)"
