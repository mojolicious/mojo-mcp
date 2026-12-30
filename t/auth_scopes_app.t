use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Server;
use Mojo::File qw(curfile);
use lib curfile->dirname->child('lib')->to_string;
use MCPHTTPTest qw(http_request);

my $server = MCP::Server->new;

$server->tool(
  name   => 'read_tool',
  scopes => ['mcp:read'],
  code   => sub ($tool, $args) {
    return 'Read result';
  }
);
$server->tool(
  name   => 'write_tool',
  scopes => ['mcp:write'],
  code   => sub ($tool, $args) {
    return 'Write result';
  }
);
$server->tool(
  name   => 'custom_tool',
  scopes => ['mcp:something.custom'],
  code   => sub ($tool, $args) {
    return 'custom result';
  }
);
$server->on(
  tools => sub ($server, $tools, $context) {
    my $c    = $context->controller;
    my $role = $c ? $c->stash('role') : '';
    return if $role eq 'admin';
    @$tools = grep { $_->name ne 'custom_tool' } @$tools;
  }
);

# Fake token validation, replace with real OAuth access token verification in production
my $tokens = {
  ro    => {scopes => ['mcp:read'],                                      role => 'user'},
  rw    => {scopes => ['mcp:read', 'mcp:write', 'mcp:something.custom'], role => 'user'},
  none  => {role   => 'user'},
  admin => {scopes => ['mcp:read', 'mcp:write', 'mcp:something.custom'], role => 'admin'}
};
my $auth = sub ($c) {
  return undef unless ($c->req->headers->authorization // '') =~ /^Bearer\s+(\S+)$/;
  return undef unless my $token = $tokens->{$1};
  $c->stash(role => $token->{role});
  return {scopes => $token->{scopes}};
};

# Changed for some callers, but always listed
my $custom = MCP::Server->new;
$custom->tool(name => $_, code => sub ($tool, $args) { 'Called ' . $tool->name }) for qw(export delete);
$custom->on(
  tools => sub ($server, $tools, $context) {
    return if $context->controller->stash('role') eq 'admin';
    for my $tool (@$tools) {
      if ($tool->name eq 'export') { $tool = $tool->new(%$tool, scopes => ['mcp:export']) }
      else {
        $tool
          = $tool->new(%$tool, code => sub ($tool, $args) { $tool->text_result('Only for admins', {is_error => 1}) });
      }
    }
  }
);
any '/custom' => $custom->to_action({auth => $auth});

$server->prompt(
  name   => 'read_prompt',
  scopes => ['mcp:read'],
  code   => sub ($prompt, $args) {
    return 'Read prompt';
  }
);
$server->prompt(
  name   => 'write_prompt',
  scopes => ['mcp:write'],
  code   => sub ($prompt, $args) {
    return 'Write prompt';
  }
);

$server->resource(
  uri    => 'file:///read',
  scopes => ['mcp:read'],
  code   => sub ($resource) {
    return 'Read resource';
  }
);
$server->resource(
  uri    => 'file:///write',
  scopes => ['mcp:write'],
  code   => sub ($resource) {
    return 'Write resource';
  }
);

get '/.well-known/oauth-protected-resource' => {
  json => {
    resource              => 'http://example.com/mcp',
    authorization_servers => ['https://auth.example.com'],
    scopes_supported      => ['mcp:read']
  }
};

my $metadata_url = 'http://example.com/.well-known/oauth-protected-resource';
any '/mcp' =>
  $server->to_action({auth => $auth, challenge_scopes => ['mcp:read', 'mcp:list'], metadata_url => $metadata_url});

my $t = Test::Mojo->new;

subtest 'Discovery' => sub {
  $t->post_ok('/mcp' => json => {})
    ->status_is(401)
    ->header_is('WWW-Authenticate' => qq{Bearer resource_metadata="$metadata_url", scope="mcp:read mcp:list"});
  $t->post_ok('/mcp'    => {Authorization => 'Bearer bogus'} => json => {})->status_is(401);
  $t->post_ok('/custom' => json => {})->status_is(401)->header_is('WWW-Authenticate' => 'Bearer');

  $t->get_ok('/.well-known/oauth-protected-resource')
    ->status_is(200)
    ->json_is('/scopes_supported'      => ['mcp:read'])
    ->json_is('/authorization_servers' => ['https://auth.example.com']);
};

subtest 'Read-only token' => sub {
  my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'),
    headers => {Authorization => 'Bearer ro'});

  subtest 'Tools' => sub {
    my $result = $client->list_tools;
    is $result->{tools}[0]{name}, 'read_tool',  'read tool present';
    is $result->{tools}[1]{name}, 'write_tool', 'write tool present without the scope';
    is $result->{tools}[2],       undef,        'custom tool hidden by role';
    is $result->{cacheScope},     'private',    'list changed by an event is private';

    is $client->call_tool('read_tool')->{content}[0]{text}, 'Read result', 'read tool call result';
    eval { $client->call_tool('write_tool') };
    like $@, qr/Error -32003: Insufficient scope/, 'write tool denied';
  };

  subtest 'Prompts' => sub {
    my $result = $client->list_prompts;
    is $result->{prompts}[0]{name}, 'read_prompt',  'read prompt present';
    is $result->{prompts}[1]{name}, 'write_prompt', 'write prompt present without the scope';
    is $result->{prompts}[2],       undef,          'no more prompts';
    is $result->{cacheScope},       'public',       'list is the same for everybody';

    is $client->get_prompt('read_prompt')->{messages}[0]{content}{text}, 'Read prompt', 'read prompt result';
    eval { $client->get_prompt('write_prompt') };
    like $@, qr/Error -32003: Insufficient scope/, 'write prompt denied';
  };

  subtest 'Resources' => sub {
    my $result = $client->list_resources;
    is $result->{resources}[0]{uri}, 'file:///read',  'read resource present';
    is $result->{resources}[1]{uri}, 'file:///write', 'write resource present without the scope';
    is $result->{resources}[2],      undef,           'no more resources';
    is $result->{cacheScope},        'public',        'list is the same for everybody';

    $result = $client->read_resource('file:///read');
    is $result->{contents}[0]{text}, 'Read resource', 'read resource result';
    is $result->{cacheScope},        'private',       'content is private';
    eval { $client->read_resource('file:///write') };
    like $@, qr/Error -32003: Insufficient scope/, 'write resource denied';
  };
};

subtest 'Token without scopes' => sub {
  my $client = MCP::Client->new(
    ua      => $t->ua,
    url     => $t->ua->server->url->path('/mcp'),
    headers => {Authorization => 'Bearer none'}
  );
  is_deeply [map { $_->{name} } @{$client->list_tools->{tools}}], ['read_tool', 'write_tool'], 'tools are listed';
  eval { $client->call_tool('read_tool') };
  like $@, qr/Error -32003: Insufficient scope/, 'read tool denied';
};

subtest 'Read-write token' => sub {
  my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'),
    headers => {Authorization => 'Bearer rw'});

  subtest 'Tools' => sub {
    my $result = $client->list_tools;
    is $result->{tools}[0]{name}, 'read_tool',  'read tool present';
    is $result->{tools}[1]{name}, 'write_tool', 'write tool present';
    is $result->{tools}[2],       undef,        'custom tool hidden by role';

    is $client->call_tool('write_tool')->{content}[0]{text}, 'Write result', 'write tool call result';
    eval { $client->call_tool('custom_tool') };
    like $@, qr/Error -32602/, 'custom tool hidden by role';
  };

  subtest 'Prompts' => sub {
    my $result = $client->list_prompts;
    is $result->{prompts}[0]{name}, 'read_prompt',  'read prompt present';
    is $result->{prompts}[1]{name}, 'write_prompt', 'write prompt present';
    is $result->{prompts}[2],       undef,          'no more prompts';

    is $client->get_prompt('write_prompt')->{messages}[0]{content}{text}, 'Write prompt', 'write prompt result';
  };

  subtest 'Resources' => sub {
    my $result = $client->list_resources;
    is $result->{resources}[0]{uri}, 'file:///read',  'read resource present';
    is $result->{resources}[1]{uri}, 'file:///write', 'write resource present';
    is $result->{resources}[2],      undef,           'no more resources';

    is $client->read_resource('file:///write')->{contents}[0]{text}, 'Write resource', 'write resource result';
  };
};

subtest 'Admin token' => sub {
  my $client = MCP::Client->new(
    ua      => $t->ua,
    url     => $t->ua->server->url->path('/mcp'),
    headers => {Authorization => 'Bearer admin'}
  );

  my $result = $client->list_tools;
  is $result->{tools}[0]{name}, 'read_tool',   'read tool present';
  is $result->{tools}[1]{name}, 'write_tool',  'write tool present';
  is $result->{tools}[2]{name}, 'custom_tool', 'custom tool present';
  is $result->{tools}[3],       undef,         'no more tools';

  is $client->call_tool('custom_tool')->{content}[0]{text}, 'custom result', 'custom tool call result';
};

subtest 'Insufficient scope challenge' => sub {
  my ($headers, $call) = http_request('tools/call', {name => 'write_tool'});
  $headers->{Authorization} = 'Bearer ro';
  $t->post_ok('/mcp' => $headers => json => $call)
    ->status_is(403)
    ->header_like('WWW-Authenticate' => qr/error="insufficient_scope"/)
    ->header_like('WWW-Authenticate' => qr/scope="mcp:write"/)
    ->header_like('WWW-Authenticate' => qr/resource_metadata="\Q$metadata_url\E"/);
};

subtest 'Forbidden by an event' => sub {
  my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/custom'));
  my $as     = sub ($token) { $client->transport->headers({Authorization => "Bearer $token"}) };
  my $names  = sub { [map { $_->{name} } @{$client->list_tools->{tools}}] };

  my $challenge;
  my $cb = $t->ua->on(
    start => sub ($ua, $tx) {
      $tx->on(finish => sub ($tx) { $challenge = $tx->res->headers->www_authenticate });
    }
  );

  # Twice, because the changes for one caller are not allowed to leak to another
  for (1 .. 2) {
    $as->('ro');
    is_deeply $names->(), ['export', 'delete'], 'both tools are listed';
    eval { $client->call_tool('export') };
    like $@, qr/Error -32003: Insufficient scope/, 'more scopes needed';
    is $challenge, 'Bearer error="insufficient_scope", scope="mcp:export"', 'right challenge';
    my $result = $client->call_tool('delete');
    ok $result->{isError}, 'is an error';
    is $result->{content}[0]{text}, 'Only for admins', 'right reason';

    $as->('admin');
    is_deeply $names->(), ['export', 'delete'], 'both tools are listed';
    is $client->call_tool('export')->{content}[0]{text}, 'Called export', 'right result';
    is $client->call_tool('delete')->{content}[0]{text}, 'Called delete', 'right result';
  }
  $t->ua->unsubscribe(start => $cb);
};

done_testing;
