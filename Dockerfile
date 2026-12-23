FROM rocker/r-ver:4.4.2

# System deps for httr2/jsonlite/xml2 only. GDAL/GEOS/udunits were for
# the pre-2.0.0 airball geospatial stack (maps/lutz) and are gone.
RUN apt-get update && apt-get install -y \
    libcurl4-openssl-dev \
    libssl-dev \
    libxml2-dev \
    libsodium-dev \
    libfontconfig1-dev \
    poppler-utils \
    && rm -rf /var/lib/apt/lists/*

# No GitHub token: airball is public. A stale GITHUB_PAT build arg
# caused HTTP 401 "Bad credentials" on the 2026-12-22 deploy.
ENV GITHUB_PAT=
RUN R -e 'install.packages(c("remotes", "plumber"), repos="https://cran.r-project.org")'

WORKDIR /app
COPY . /app

# airball is installed from master via DESCRIPTION Remotes
# (injury asset fix, airball PR #22 injury category fix, 2026-12-23);
# meta.airball_version in every response records what served it.
# hoopR (airball Suggests) must be present for the default
# schedule source, so install it explicitly.
# Posit Package Manager serves prebuilt Linux binaries for this
# image (Ubuntu noble, the rocker/r-ver base); compiling hoopR's dependency tree from
# CRAN source failed on Render. dependencies=NA installs Imports
# only -- TRUE would also pull Suggests such as arrow.
# pdftools/arrow are NOT installed: pdftools binary install failed
# on Render 2026-12-22 (missing otelsdk); airball falls back to
# pdftotext (poppler-utils above), hoopR loaders work without arrow.
RUN R -e 'options(HTTPUserAgent=sprintf("R/%s R (%s)", getRversion(), paste(getRversion(), R.version["platform"], R.version["arch"], R.version["os"]))); install.packages(c("hoopR"), dependencies=NA, repos="https://packagemanager.posit.co/cran/__linux__/noble/latest"); if (!requireNamespace("hoopR", quietly=TRUE)) stop("hoopR failed to install")'
RUN R -e 'remotes::install_deps(dependencies=TRUE, repos="https://cran.r-project.org"); if (!requireNamespace("airball", quietly=TRUE)) stop("airball failed to install")'

EXPOSE 8000
CMD R -e 'pr <- plumber::pr("plumber.R"); pr$run(host="0.0.0.0", port=as.numeric(Sys.getenv("PORT", "8000")))'
