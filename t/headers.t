use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(HEADER_MISMATCH INVALID_PARAMS META_CLIENT_CAPABILITIES META_PROTOCOL_VERSION),
  qw(METHOD_NOT_FOUND PROTOCOL_VERSION UNSUPPORTED_PROTOCOL_VERSION);
use MCP::Server;
use MCP::Tool;

my $server = MCP::Server->new;

$server->tool(
  name         => 'search',
  input_schema => {
    type       => 'object',
    properties => {
      exact  => {type => ['boolean', 'null'], 'x-mcp-header' => 'Exact'},
      query  => {type => 'string',            'x-mcp-header' => 'Query'},
      limit  => {type => 'integer',           'x-mcp-header' => 'Limit'},
      pretty => {type => 'boolean',           'x-mcp-header' => 'Pretty'},
      notes  => {type => ['string', 'null'],  'x-mcp-header' => 'Notes'},
      filter => {type => 'object',            properties     => {tag => {type => 'string', 'x-mcp-header' => 'Tag'}}}
    }
  },
  code => sub ($tool, $args) {
    return 'searched';
  }
);
$server->tool(
  name => "Ünicode",
  code => sub ($tool, $args) {
    return 'unicode';
  }
);

$server->on(
  tools => sub ($server, $tools, $context) {
    push @$tools,
      MCP::Tool->new(
      name         => 'dynamic',
      input_schema => {type => 'object', properties => {region => {type => 'string', 'x-mcp-header' => 'Region'}}},
      code         => sub ($tool, $args) {'dynamic'}
      );
  }
);

any '/mcp' => $server->to_action({origins => ['https://example.com']});

my $invalid = MCP::Server->new;
$invalid->tool(name => 'valid', code => sub ($tool, $args) {'valid'});
$invalid->tool(
  name         => 'invalid',
  input_schema => {type => 'object', properties => {rate => {type => 'number', 'x-mcp-header' => 'Rate'}}},
  code         => sub ($tool, $args) {'invalid'}
);

any '/invalid' => $invalid->to_action;

my $t = Test::Mojo->new;

sub call ($name, $args, $headers) {
  my $meta = {META_CLIENT_CAPABILITIES() => {}, META_PROTOCOL_VERSION() => PROTOCOL_VERSION};
  my $body = {
    jsonrpc => '2.0',
    id      => 1,
    method  => 'tools/call',
    params  => {name => $name, arguments => $args, _meta => $meta}
  };
  my %all = ('MCP-Protocol-Version' => PROTOCOL_VERSION, 'Mcp-Method' => 'tools/call', 'Mcp-Name' => $name, %$headers);
  delete @all{grep { !defined $all{$_} } keys %all};
  return $t->post_ok('/mcp' => \%all => json => $body);
}

subtest 'Routing headers' => sub {
  call('search', {}, {})->status_is(200)->json_is('/result/content/0/text' => 'searched');

  my $lower = {'Mcp-Method' => undef, 'Mcp-Name' => undef, 'mcp-method' => 'tools/call', 'mcp-name' => 'search'};
  call('search', {}, $lower)->status_is(200)->json_is('/result/content/0/text' => 'searched');

  call('search', {}, {'Mcp-Method' => undef})
    ->status_is(400)
    ->json_is('/error/code'    => HEADER_MISMATCH)
    ->json_is('/error/message' => 'Missing Mcp-Method header');

  call('search', {}, {'Mcp-Method' => 'tools/list'})
    ->status_is(400)
    ->json_is('/error/message' => 'Mcp-Method header does not match the request body');

  call('search', {}, {'Mcp-Name' => undef})->status_is(400)->json_is('/error/message' => 'Missing Mcp-Name header');

  call('search', {}, {'Mcp-Name' => 'other'})
    ->status_is(400)
    ->json_is('/error/message' => 'Mcp-Name header does not match the request body');
};

subtest 'Protocol version' => sub {
  call('search', {}, {'MCP-Protocol-Version' => undef})
    ->status_is(400)
    ->json_is('/error/code'    => HEADER_MISMATCH)
    ->json_is('/error/message' => 'Missing MCP-Protocol-Version header');

  call('search', {}, {'MCP-Protocol-Version' => '2025-11-25'})
    ->status_is(400)
    ->json_is('/error/message' => 'MCP-Protocol-Version header does not match the request body');
};

subtest 'Base64 sentinel' => sub {
  call("Ünicode", {}, {'Mcp-Name' => '=?base64?w5xuaWNvZGU=?='})
    ->status_is(200)
    ->json_is('/result/content/0/text' => 'unicode');

  call("Ünicode", {}, {'Mcp-Name' => "Ünicode"})
    ->status_is(400)
    ->json_is('/error/message' => 'Invalid Mcp-Name header');

  call('=?base64?x?=', {}, {'Mcp-Name' => '=?base64?PT9iYXNlNjQ/eD89?='})
    ->status_is(200)
    ->json_is('/error/code' => INVALID_PARAMS);

  # Literal value, invalid characters, and missing padding
  for my $name ('=?base64?x?=', '=?base64?w5xu!!!aWNvZGU=?=', '=?base64?w5xuaWNvZGU?=') {
    call("Ünicode", {}, {'Mcp-Name' => $name})
      ->status_is(400)
      ->json_is('/error/code'    => HEADER_MISMATCH)
      ->json_is('/error/message' => 'Invalid Mcp-Name header');
  }
};

subtest 'Whitespace' => sub {
  call("Ünicode", {}, {'Mcp-Method' => " tools/call\t", 'Mcp-Name' => '  =?base64?w5xuaWNvZGU=?=  '})
    ->status_is(200)
    ->json_is('/result/content/0/text' => 'unicode');
};

subtest 'Parameter headers' => sub {
  my $args = {query => 'perl', limit => 10, pretty => \1, filter => {tag => 'news'}};
  my $all
    = {'Mcp-Param-Query' => 'perl', 'Mcp-Param-Limit' => 10, 'Mcp-Param-Pretty' => 'true', 'Mcp-Param-Tag' => 'news'};
  call('search', $args, $all)->status_is(200)->json_is('/result/content/0/text' => 'searched');

  call('search', $args, {%$all, 'Mcp-Param-Limit' => '10.0'})
    ->status_is(200)
    ->json_is('/result/content/0/text' => 'searched');

  call('search', $args, {%$all, 'Mcp-Param-Limit' => '11'})
    ->status_is(400)
    ->json_is('/error/message' => 'Mcp-Param-Limit header does not match the request body');

  call('search', $args, {%$all, 'Mcp-Param-Tag' => undef})
    ->status_is(400)
    ->json_is('/error/message' => 'Missing Mcp-Param-Tag header');

  call('search', {query => 'perl'}, {'Mcp-Param-Query' => 'perl'})
    ->status_is(200)
    ->json_is('/result/content/0/text' => 'searched');

  call('search', {query => 'perl'}, {'Mcp-Param-Query' => 'perl', 'Mcp-Param-Limit' => 10})
    ->status_is(400)
    ->json_is('/error/message' => 'Unexpected Mcp-Param-Limit header');

  call('search', {exact => \1}, {'Mcp-Param-Exact' => 'true'})
    ->status_is(200)
    ->json_is('/result/content/0/text' => 'searched');

  call('search', {notes => undef}, {})->status_is(200)->json_is('/result/content/0/text' => 'searched');

  call('search', {notes => undef}, {'Mcp-Param-Notes' => ''})
    ->status_is(400)
    ->json_is('/error/message' => 'Unexpected Mcp-Param-Notes header');
};

subtest 'Parameter headers (tool added by event)' => sub {
  call('dynamic', {region => 'eu'}, {'Mcp-Param-Region' => 'eu'})
    ->status_is(200)
    ->json_is('/result/content/0/text' => 'dynamic');

  call('dynamic', {region => 'eu'}, {'Mcp-Param-Region' => 'us'})
    ->status_is(400)
    ->json_is('/error/code'    => HEADER_MISMATCH)
    ->json_is('/error/message' => 'Mcp-Param-Region header does not match the request body');

  call('dynamic', {region => 'eu'}, {})->status_is(400)->json_is('/error/message' => 'Missing Mcp-Param-Region header');
};

subtest 'Parameter headers (client)' => sub {
  my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'));

  my @sent;
  my $cb   = $client->ua->on(start => sub ($ua, $tx) { push @sent, $tx->req->headers->to_hash });
  my $args = {exact => \0, query => ' ♥ ', limit => 10, pretty => \1, notes => undef, filter => {tag => ' padded '}};
  is $client->call_tool('search', $args)->{content}[0]{text}, 'searched', 'tool call result';
  is_deeply [map { $_->{'Mcp-Method'} } @sent], ['tools/call', 'tools/list', 'tools/call'], 'schema has been fetched';

  @sent = ();
  is $client->call_tool('search', $args)->{content}[0]{text}, 'searched', 'tool call result';
  is_deeply [map { $_->{'Mcp-Method'} } @sent], ['tools/call'], 'schema has been remembered';
  is $sent[0]{'Mcp-Param-Exact'},  'false',                   'nullable boolean';
  is $sent[0]{'Mcp-Param-Limit'},  '10',                      'integer';
  is $sent[0]{'Mcp-Param-Notes'},  undef,                     'null is omitted';
  is $sent[0]{'Mcp-Param-Pretty'}, 'true',                    'boolean';
  is $sent[0]{'Mcp-Param-Query'},  '=?base64?IOKZpSA=?=',     'Unicode is encoded';
  is $sent[0]{'Mcp-Param-Tag'},    '=?base64?IHBhZGRlZCA=?=', 'padding is encoded';

  $client->ua->unsubscribe(start => $cb);
};

subtest 'Invalid annotations (client)' => sub {
  my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/invalid'));

  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, shift };
  is_deeply [map { $_->{name} } @{$client->list_tools->{tools}}], ['valid'], 'invalid tool is left out';
  is scalar @warnings, 1, 'one warning';
  like $warnings[0], qr/Ignoring tool "invalid" with invalid x-mcp-header annotations/, 'right warning';
};

subtest 'Request meta' => sub {
  my $body    = {jsonrpc => '2.0', id => 1, method => 'tools/list', params => {}};
  my $headers = {'MCP-Protocol-Version' => PROTOCOL_VERSION, 'Mcp-Method' => 'tools/list'};
  $t->post_ok('/mcp' => $headers => json => $body)
    ->status_is(400)
    ->json_is('/error/code'    => INVALID_PARAMS)
    ->json_is('/error/message' => 'Missing protocol version');

  $body->{params}{_meta} = {META_PROTOCOL_VERSION() => PROTOCOL_VERSION};
  $t->post_ok('/mcp' => $headers => json => $body)
    ->status_is(400)
    ->json_is('/error/message' => 'Missing client capabilities');

  $body->{params}{_meta} = {META_CLIENT_CAPABILITIES() => {}, META_PROTOCOL_VERSION() => '2025-11-25'};
  $t->post_ok('/mcp' => {%$headers, 'MCP-Protocol-Version' => '2025-11-25'} => json => $body)
    ->status_is(400)
    ->json_is('/error/code'           => UNSUPPORTED_PROTOCOL_VERSION)
    ->json_is('/error/data/supported' => [PROTOCOL_VERSION])
    ->json_is('/error/data/requested' => '2025-11-25');
};

subtest 'Unknown method' => sub {
  my $meta    = {META_CLIENT_CAPABILITIES() => {}, META_PROTOCOL_VERSION() => PROTOCOL_VERSION};
  my $body    = {jsonrpc => '2.0', id => 1, method => 'ping', params => {_meta => $meta}};
  my $headers = {'MCP-Protocol-Version' => PROTOCOL_VERSION, 'Mcp-Method' => 'ping'};
  $t->post_ok('/mcp' => $headers => json => $body)->status_is(404)->json_is('/error/code' => METHOD_NOT_FOUND);
};

subtest 'Notifications' => sub {
  my $body = {jsonrpc => '2.0', method => 'notifications/cancelled', params => {requestId => 1}};
  $t->post_ok('/mcp' => json => $body)->status_is(202)->content_is('');
};

subtest 'Origin' => sub {
  my $meta    = {META_CLIENT_CAPABILITIES() => {}, META_PROTOCOL_VERSION() => PROTOCOL_VERSION};
  my $body    = {jsonrpc => '2.0', id => 1, method => 'tools/list', params => {_meta => $meta}};
  my $headers = {'MCP-Protocol-Version' => PROTOCOL_VERSION, 'Mcp-Method' => 'tools/list'};
  $t->post_ok('/mcp' => {%$headers, Origin => 'https://example.com'} => json => $body)->status_is(200);
  $t->post_ok('/mcp' => {%$headers, Origin => 'https://evil.com'}    => json => $body)
    ->status_is(403)
    ->json_is('/error' => 'Origin not allowed');
};

subtest 'Invalid JSON' => sub {
  $t->post_ok('/mcp' => {'Content-Type' => 'application/json'} => 'not json')
    ->status_is(400)
    ->json_is('/error' => 'Invalid JSON');
};

done_testing;
