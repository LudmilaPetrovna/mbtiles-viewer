#!/usr/bin/perl
use strict;
use warnings;
use IO::Socket::INET;
use DBI;
use GD;
use Getopt::Long;
use File::Basename;
use POSIX ();

$SIG{CHLD} = 'IGNORE';
$SIG{PIPE} = 'IGNORE';

my $mbtiles_file;
my $sas_dir;
my $tilemill = 0;
my $listen   = '0.0.0.0:8888';
my $help     = 0;

GetOptions(
    'mbtiles=s' => \$mbtiles_file,
    'sas=s'     => \$sas_dir,
    'tilemill'  => \$tilemill,
    'listen=s'  => \$listen,
    'help|h'    => \$help,
) or usage(1);

usage(0) if $help;

if ($mbtiles_file && $sas_dir) {
    print STDERR "Cannot specify both --mbtiles and --sas\n";
    usage(1);
}
unless ($mbtiles_file || $sas_dir) {
    print STDERR "Specify either --mbtiles <file> or --sas <dir>\n";
    usage(1);
}
if ($mbtiles_file && ! -f $mbtiles_file) {
    die "MBTiles file not found: $mbtiles_file\n";
}
if ($sas_dir && ! -d $sas_dir) {
    die "SAS.Planet directory not found: $sas_dir\n";
}

sub usage {
    my $code = shift // 0;
    print STDERR <<USAGE;
Usage:
  $0 --mbtiles <file.mbtiles> [--tilemill] [--listen 0.0.0.0:8888]
  $0 --sas <title_directory>  [--tilemill] [--listen 0.0.0.0:8888]

Options:
  --mbtiles FILE   Path to .mbtiles SQLite file
  --sas DIR        Path to SAS.Planet title directory (parent of z<N>/...)
  --tilemill       Invert Y coordinate (TMS scheme)
  --listen H:P     Listen address, default 0.0.0.0:8888
USAGE
    exit $code;
}

my ($host, $port);
if ($listen =~ /^\[?([^\]]+?)\]?:(\d+)$/) {
    ($host, $port) = ($1, $2);
} elsif ($listen =~ /^(\d+)$/) {
    ($host, $port) = ('0.0.0.0', $1);
} else {
    die "Bad --listen value: $listen (expected HOST:PORT)\n";
}

my $script_dir = dirname(__FILE__);

for my $f (qw(leaflet.js leaflet.css)) {
    unless (-e "$script_dir/$f") {
        warn "WARNING: $script_dir/$f not found. Map page will not render.\n";
        warn "  Place leaflet.js and leaflet.css next to this script.\n";
        warn "  E.g. on a machine with internet access:\n";
        warn "    curl -o leaflet.js  https://unpkg.com/leaflet\@1.9.4/dist/leaflet.js\n";
        warn "    curl -o leaflet.css https://unpkg.com/leaflet\@1.9.4/dist/leaflet.css\n";
        last;
    }
}

my $server = IO::Socket::INET->new(
    LocalAddr => $host,
    LocalPort => $port,
    Listen    => 50,
    ReuseAddr => 1,
    Proto     => 'tcp',
) or die "Cannot listen on $host:$port: $!\n";

print "Listening on http://$host:$port/\n";
print "Mode: ", ($mbtiles_file ? "MBTiles ($mbtiles_file)" : "SAS.Planet ($sas_dir)"), "\n";
print "Tilemill (inverted Y): ", ($tilemill ? "yes" : "no"), "\n";

while (1) {
    my $client = $server->accept() or next;
    my $pid = fork();
    if (!defined $pid) {
        warn "fork failed: $!";
        close $client;
        next;
    }
    if ($pid == 0) {
        close $server;
        eval { handle_client($client); };
        warn "client error: $@" if $@;
        shutdown($client, 2);
        close $client;
        POSIX::_exit(0);
    }
    close $client;
}

sub handle_client {
    my $sock = shift;
    binmode $sock;

    my $req = read_request($sock);
    return unless $req;

    my ($method, $path) = $req =~ /^(\S+)\s+(\S+)/;
    return unless defined $method;

    $path =~ s/\?.*//;

    if ($method eq 'OPTIONS') {
        send_response($sock, 204, undef, undef);
        return;
    }

    if ($path eq '/') {
        redirect($sock, '/mapview.html');
    } elsif ($path eq '/mapview.html') {
        send_response($sock, 200, 'text/html; charset=utf-8', mapview_html());
    } elsif ($path eq '/leaflet.js') {
        send_file($sock, "$script_dir/leaflet.js", 'application/javascript');
    } elsif ($path eq '/leaflet.css') {
        send_file($sock, "$script_dir/leaflet.css", 'text/css');
    } elsif ($path =~ m{^/tile/(\d+)/(\d+)/(\d+)(?:\.\w+)?$}) {
        serve_tile($sock, $1+0, $2+0, $3+0);
    } else {
        send_response($sock, 404, 'text/plain', "Not Found\n");
    }
}

sub read_request {
    my $sock = shift;
    my $req = '';
    local $/ = "\r\n";
    while (my $line = <$sock>) {
        $req .= $line;
        last if $line eq "\r\n" || $line eq "\n";
        last if length($req) > 16384;
    }
    return $req;
}

sub common_headers {
    return (
        "Cache-Control: no-store, no-cache, must-revalidate, max-age=0",
        "Pragma: no-cache",
        "Expires: 0",
        "Access-Control-Allow-Origin: *",
        "Access-Control-Allow-Methods: GET, POST, OPTIONS",
        "Access-Control-Allow-Headers: *",
        "Connection: close",
    );
}

my %REASON = (
    200 => 'OK', 204 => 'No Content', 302 => 'Found',
    404 => 'Not Found', 500 => 'Internal Server Error',
);

sub send_response {
    my ($sock, $code, $ctype, $body) = @_;
    my $reason = $REASON{$code} || 'OK';
    my @h = ("HTTP/1.0 $code $reason");
    push @h, "Content-Type: $ctype" if defined $ctype;
    push @h, "Content-Length: " . (defined $body ? length($body) : 0);
    push @h, common_headers();
    print $sock join("\r\n", @h), "\r\n\r\n";
    print $sock $body if defined $body;
}

sub redirect {
    my ($sock, $loc) = @_;
    my @h = (
        "HTTP/1.0 302 Found",
        "Location: $loc",
        "Content-Length: 0",
        common_headers(),
    );
    print $sock join("\r\n", @h), "\r\n\r\n";
}

sub send_file {
    my ($sock, $path, $ctype) = @_;
    open my $fh, '<:raw', $path or do {
        send_response($sock, 404, 'text/plain', "Not Found\n");
        return;
    };
    local $/;
    my $body = <$fh>;
    close $fh;
    send_response($sock, 200, $ctype, $body);
}

sub detect_mime {
    my $d = shift;
    return 'application/octet-stream' unless defined $d && length($d) >= 4;
    return 'image/png'  if substr($d, 0, 8) eq "\x89PNG\r\n\x1a\n";
    return 'image/jpeg' if substr($d, 0, 3) eq "\xFF\xD8\xFF";
    return 'image/gif'  if substr($d, 0, 4) eq 'GIF8';
    return 'image/webp' if length($d) >= 12 && substr($d, 0, 4) eq 'RIFF' && substr($d, 8, 4) eq 'WEBP';
    return 'application/x-protobuf' if substr($d, 0, 2) eq "\x1f\x8b";
    return 'application/octet-stream';
}

sub serve_tile {
    my ($sock, $z, $x, $y) = @_;
    my $effective_y = $tilemill ? ((1 << $z) - 1 - $y) : $y;

    my $blob = $mbtiles_file
        ? get_mbtiles_tile($z, $x, $effective_y)
        : get_sas_tile($z, $x, $effective_y);

    if (defined $blob) {
        send_response($sock, 200, detect_mime($blob), $blob);
    } else {
        send_response($sock, 200, 'image/png', placeholder_tile($z, $x, $effective_y));
    }
}

sub placeholder_tile {
    my ($z, $ox, $oy) = @_;
    my $im = GD::Image->new(256, 256);
    my $bg     = $im->colorAllocate( 40,  40,  40);
    my $border = $im->colorAllocate( 80,  80,  80);
    my $color  = $im->colorAllocate(200, 200, 200);

    $im->filledRectangle(0, 0, 255, 255, $bg);
    $im->rectangle(0, 0, 255, 255, $border);

    my $font  = gdMediumBoldFont;
    my $fw    = $font->width;
    my $fh    = $font->height;
    my $line1 = "No tile available";
    my $line2 = "z=$z ox=$ox oy=$oy";

    $im->string($font, int((256 - length($line1) * $fw) / 2), 128 - $fh - 2, $line1, $color);
    $im->string($font, int((256 - length($line2) * $fw) / 2), 128 + 2,        $line2, $color);

    return $im->png;
}

sub get_mbtiles_tile {
    my ($z, $x, $y) = @_;
    my $dbh = DBI->connect("dbi:SQLite:dbname=$mbtiles_file", '', '', {
        RaiseError => 0, PrintError => 0, sqlite_unicode => 0,
    }) or return undef;
    my $row = $dbh->selectrow_arrayref(
        "SELECT tile_data FROM tiles WHERE zoom_level=? AND tile_column=? AND tile_row=?",
        undef, $z, $x, $y
    );
    $dbh->disconnect;
    return $row ? $row->[0] : undef;
}

sub get_sas_tile {
    my ($z, $x, $y) = @_;
    my $sas_z = $z + 1;  # SAS uses level+1 in directory name
    my $db_file = sprintf("%s/z%d/%d/%d/%d.%d.sqlitedb",
        $sas_dir, $sas_z, $x >> 10, $y >> 10, $x >> 8, $y >> 8);
    return undef unless -f $db_file;
    my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', {
        RaiseError => 0, PrintError => 0, sqlite_unicode => 0,
    }) or return undef;
    my $row = $dbh->selectrow_arrayref(
        "SELECT b FROM t WHERE x=? AND y=? LIMIT 1",
        undef, $x, $y
    );
    $dbh->disconnect;
    return $row ? $row->[0] : undef;
}

sub mapview_html {
    return <<'HTML';
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>mbtiles view</title>
<link rel="stylesheet" href="/leaflet.css"/>
<style>
html,body,#map{height:100%;margin:0;padding:0;background:#1a1a1a;}
</style>
</head>
<body>
<div id="map"></div>
<script src="/leaflet.js"></script>
<script>
var map = L.map('map', {
    center: [0, 0],
    zoom: 2,
    minZoom: 0,
    maxZoom: 30,
    attributionControl: false,
    worldCopyJump: false
});
L.tileLayer('/tile/{z}/{x}/{y}', {
    minZoom: 0,
    maxZoom: 30,
    tileSize: 256
}).addTo(map);
</script>
</body>
</html>
HTML
}
