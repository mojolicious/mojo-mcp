use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::ResourceTemplate;
use MCP::Server;
use Mojo::Promise;

my $server = MCP::Server->new;
$server->resource(uri => 'user://admin/profile', code => sub ($resource) {'Exact match'});
$server->resource_template(
  annotations  => {audience => ['user']},
  cache_ttl    => 60_000,
  description  => 'User profiles',
  mime_type    => 'text/markdown',
  name         => 'profile',
  title        => 'User profile',
  uri_template => 'user://{name}/profile',
  code         => sub ($resource, $args) {
    return undef if $args->{name} eq 'nobody';
    return "Profile of $args->{name}";
  }
);
$server->resource_template(
  name         => 'async',
  uri_template => 'async://{id}',
  code         => sub ($resource, $args) {
    return Mojo::Promise->resolve($args->{id} eq 'missing' ? undef : "Async $args->{id}");
  }
);
$server->resource_template(
  name         => 'secret',
  scopes       => ['mcp:secret'],
  uri_template => 'secret://{id}',
  code         => sub ($resource, $args) {"Secret $args->{id}"}
);

any '/mcp' => $server->to_action({
  auth => sub ($c) {
    return {scopes => [split / /, $c->req->headers->header('X-Scopes') // '']};
  }
});

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'));

subtest 'Matching' => sub {
  my $args = sub ($template, $uri) {
    my $resource
      = MCP::ResourceTemplate->new(uri_template => $template, code => sub ($resource, $args) { {contents => $args} })
      ->match($uri);
    return $resource ? $resource->call(undef)->{contents} : undef;
  };

  is_deeply $args->('file:///{path}',     'file:///a.txt'), {path => 'a.txt'}, 'simple';
  is_deeply $args->('file:///{path}',     'file:///a/b.txt'), undef, 'no slashes';
  is_deeply $args->('file:///{+path}',    'file:///a/b.txt'), {path  => 'a/b.txt'},         'reserved';
  is_deeply $args->('db://{table}/{id}',  'db://us%20ers/7'), {table => 'us ers', id => 7}, 'two values';
  is_deeply $args->('db://{table}/{id}',  'db://users/'), undef, 'missing value';
  is_deeply $args->('db://{table}/{id}',  'db://%E2%99%A5/7'), {table => '♥', id => 7}, 'encoded Unicode';
  is_deeply $args->('db://{table}/{id}',  'db://♥/7'),         {table => '♥', id => 7}, 'plain Unicode';
  is_deeply $args->('file:///{path}',     'file:///%ff'),   undef, 'invalid UTF-8';
  is_deeply $args->('file:///{path}.txt', 'file:///aXtxt'), undef, 'literals are quoted';
  is_deeply $args->('file:///fixed',      'file:///fixed'), {},              'no expressions';
  is_deeply $args->('file:///{path}',     "file:///a\n"),   {path => "a\n"}, 'newline is not ignored';

  eval { $args->('search://docs{?q}', 'search://docs?q=1') };
  like $@, qr/Unsupported URI template expression "\{\?q\}"/, 'unsupported expression';
};

subtest 'List' => sub {
  my $result = $client->list_resource_templates;
  is_deeply $result->{resourceTemplates}[0],
    {
    annotations => {audience => ['user']},
    description => 'User profiles',
    mimeType    => 'text/markdown',
    name        => 'profile',
    title       => 'User profile',
    uriTemplate => 'user://{name}/profile'
    },
    'right template';
  is_deeply $result->{resourceTemplates}[1],
    {description => 'Generic MCP resource template', name => 'async', uriTemplate => 'async://{id}'},
    'no optional fields';
  is $result->{resourceTemplates}[2], undef,     'scoped template is hidden';
  is $result->{cacheScope},           'private', 'cache scope';
  is $result->{ttlMs},                0,         'cache ttl';

  is scalar @{$client->list_resources->{resources}}, 1, 'templates are not listed as resources';
};

subtest 'Read' => sub {
  my $result = $client->read_resource('user://sri/profile');
  is_deeply $result->{contents},
    [{mimeType => 'text/markdown', text => 'Profile of sri', uri => 'user://sri/profile'}], 'right contents';
  is $result->{cacheScope}, 'public', 'cache scope';
  is $result->{ttlMs},      60_000,   'cache ttl';

  is $client->read_resource('user://admin/profile')->{contents}[0]{text}, 'Exact match', 'resources take precedence';
  is $client->read_resource('async://1')->{contents}[0]{text},            'Async 1',     'async';
};

subtest 'Not found' => sub {
  eval { $client->read_resource('user://nobody/profile') };
  like $@, qr/Error -32602: Resource not found/, 'right error';
  eval { $client->read_resource('async://missing') };
  like $@, qr/Error -32602: Resource not found/, 'right error';
  eval { $client->read_resource('other://1') };
  like $@, qr/Error -32602: Resource 'other:\/\/1' not found/, 'right error';
};

subtest 'Scopes' => sub {
  eval { $client->read_resource('secret://1') };
  like $@, qr/Error -32003: Insufficient scope/, 'right error';

  $client->headers({'X-Scopes' => 'mcp:secret'});
  is $client->read_resource('secret://1')->{contents}[0]{text},      'Secret 1', 'right contents';
  is $client->list_resource_templates->{resourceTemplates}[2]{name}, 'secret',   'template is listed';
  is_deeply $server->oauth_metadata->{scopes_supported}, ['mcp:secret'], 'scopes supported';
};

subtest 'Per-caller templates' => sub {
  my $cb = $server->on(resource_templates => sub ($server, $templates, $context) { @$templates = () });
  is_deeply $client->list_resource_templates->{resourceTemplates}, [], 'no templates';
  eval { $client->read_resource('user://sri/profile') };
  like $@, qr/Error -32602: Resource 'user:\/\/sri\/profile' not found/, 'right error';
  $server->unsubscribe(resource_templates => $cb);
};

subtest 'Capabilities' => sub {
  my $templates = MCP::Server->new;
  is $templates->handle(discover())->{result}{capabilities}{resources}, undef, 'no resources';
  $templates->resource_template;
  is_deeply $templates->handle(discover())->{result}{capabilities}{resources}, {}, 'templates are resources';
};

sub discover { return ($client->build_request('server/discover'), MCP::Server::Context->new) }

done_testing;
