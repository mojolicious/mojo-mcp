package MCPHTTPTest;
use Mojo::Base 'Exporter', -signatures;

use MCP::Client;
use MCP::Headers qw(name_header);

our @EXPORT_OK = qw(http_request);

# Headers and body of a valid request, for tests that need to change or send it without a client
sub http_request ($method, $params = {}) {
  my $client  = MCP::Client->new;
  my $request = $client->build_request($method, $params);
  my $headers = {'MCP-Protocol-Version' => $client->protocol_version, 'Mcp-Method' => $method};
  if (defined(my $name = name_header($request))) { $headers->{'Mcp-Name'} = $name }
  return $headers, $request;
}

1;
