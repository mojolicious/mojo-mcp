use Mojo::Base -strict, -signatures;

use Mojo::File qw(curfile);
use lib curfile->dirname->sibling('lib')->to_string;
use MCPTestServer qw(test_server);

test_server->to_stdio;

# A server that does not want to go away
if (@ARGV && $ARGV[0] eq '--stubborn') {
  $SIG{TERM} = 'IGNORE';
  sleep 60;
}
