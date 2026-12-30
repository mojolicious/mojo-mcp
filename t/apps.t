use Mojo::Base -strict, -signatures;

use Test::More;

use MCP::Client;
use MCP::Server;
use Mojo::JSON qw(true);

my $id   = 'io.modelcontextprotocol/ui';
my $type = 'text/html;profile=mcp-app';

my $server = MCP::Server->new;
my $apps   = $server->extension('Apps');
my $ui     = {csp => {connectDomains => ['https://example.com']}, prefersBorder => true};
$apps->resource(
  uri  => 'ui://clock',
  meta => {'com.example/foo' => 'bar'},
  ui   => $ui,
  code => sub ($resource) {'<!DOCTYPE html>'}
);
$apps->resource(uri => 'ui://plain', mime_type => 'text/plain', code => sub ($resource) {'<!DOCTYPE html>'});
$apps->tool(
  name => 'clock',
  meta => {'com.example/foo' => 'bar'},
  ui   => {resourceUri       => 'ui://clock', visibility => ['model']},
  code => sub ($tool, $args) { $apps->is_supported($tool->context) ? 'App' : 'Text' }
);
$apps->tool(name => 'update', ui => {visibility => ['app']}, code => sub ($tool, $args) {'Updated'});

my $client = MCP::Client->new(server => $server);

subtest 'Capabilities' => sub {
  is_deeply $client->discover->{capabilities}{extensions}, {$id => {}}, 'extension advertised';
};

subtest 'Tools' => sub {
  my ($clock, $update) = @{$client->list_tools->{tools}};
  is_deeply $clock->{_meta},
    {'com.example/foo' => 'bar', ui => {resourceUri => 'ui://clock', visibility => ['model']}}, 'right metadata';
  is_deeply $update->{_meta}, {ui => {visibility => ['app']}}, 'tool without a page';

  eval { $apps->tool(name => 'broken', ui => {resourceUri => 'ui://missing'}) };
  like $@, qr/^Resource "ui:\/\/missing" does not exist at \Q@{[__FILE__]}\E/, 'right error';
};

subtest 'Resources' => sub {
  my $meta = {'com.example/foo' => 'bar', ui => $ui};
  my ($clock, $plain) = @{$client->list_resources->{resources}};
  is $clock->{mimeType}, $type, 'right MIME type';
  is_deeply $clock->{_meta}, $meta, 'right metadata';
  is $plain->{mimeType}, $type, 'MIME type cannot be changed';
  is $plain->{_meta},    undef, 'no metadata';

  is_deeply $client->read_resource('ui://clock')->{contents},
    [{uri => 'ui://clock', mimeType => $type, text => '<!DOCTYPE html>', _meta => $meta}], 'metadata with the content';
  is_deeply $client->read_resource('ui://plain')->{contents},
    [{uri => 'ui://plain', mimeType => $type, text => '<!DOCTYPE html>'}], 'content without metadata';

  for my $uri (undef, '', 'ui://', 'file:///ui://', "\nui://clock") {
    ok !eval { $apps->resource(uri => $uri); 1 }, 'invalid address';
    like $@, qr/does not start with ui:\/\/ at \Q@{[__FILE__]}\E/, 'right error';
  }
};

subtest 'Client support' => sub {
  my $call = sub ($capabilities) {
    my $client = MCP::Client->new(capabilities => $capabilities, server => $server);
    return $client->call_tool('clock')->{content}[0]{text};
  };
  is $call->({extensions => {$id => {mimeTypes => ['text/plain', $type]}}}), 'App', 'supported';

  my @unsupported = ({}, {mimeTypes => []}, {mimeTypes => ['text/html']}, {mimeTypes => $type}, {mimeTypes => [undef]});
  is $call->({extensions => {$id => $_}}), 'Text', 'not supported' for @unsupported, [], 'x', undef;
  is $call->($_), 'Text', 'not supported' for { }
  , {extensions => {}}, {extensions => []};
};

done_testing;
