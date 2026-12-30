package MCP;
use Mojo::Base -base, -signatures;

our $VERSION = '1.00';

1;

=encoding utf8

=head1 NAME

MCP - Model Context Protocol Perl SDK

=head1 SYNOPSIS

  use Mojolicious::Lite -signatures;

  use MCP::Server;

  my $server = MCP::Server->new;
  $server->tool(
    name        => 'time',
    description => 'Get the current local time',
    code        => sub ($tool, $args) {
      return localtime(time);
    }
  );

  any '/mcp' => $server->to_action;

  app->start;

=head1 DESCRIPTION

Connect Perl with AI using the Model Context Protocol (MCP). An MCP server hands a model three kinds of things:
L<tools|MCP::Tool> it can call, L<prompts|MCP::Prompt> it can start from, and L<resources|MCP::Resource> it can read.
At its core MCP is all about text processing, which makes it a great fit for Perl.

The protocol revision implemented is C<2026-07-28>, and it is stateless. There is no handshake and no session, every
request stands on its own, so an MCP endpoint is just another route in your L<Mojolicious> application and scales
the same way.

Read on for a tour, or go straight to L<MCP::Server> for the reference documentation.

=head1 TUTORIAL

A walk through building MCP applications with Perl, from a single tool to a deployed web service.

=head2 Concepts

A server exposes three kinds of primitives, and you can mix them freely.

  # Called by the model, whenever it decides to
  $server->tool(name => 'deploy', code => sub ($tool, $args) {...});

  # Picked by the user, usually from a menu
  $server->prompt(name => 'review', code => sub ($prompt, $args) {...});

  # Read by the client, to put into context
  $server->resource(uri => 'file:///readme', code => sub ($resource) {...});

L<Tools|MCP::Tool> are functions the model calls on its own, and are what most servers are made of.
L<Prompts|MCP::Prompt> are templates a user invokes deliberately. L<Resources|MCP::Resource> are documents a client
attaches to a conversation. Everything else in this tutorial builds on those three.

=head2 Your first server

This is a complete MCP server that gives a model access to your local Perl documentation.

  use Mojo::Base -strict, -signatures;

  use MCP::Server;

  my $server = MCP::Server->new(name => 'PerldocServer');

  $server->tool(
    name         => 'perldoc',
    description  => 'Look up the documentation of a Perl module',
    input_schema => {
      type       => 'object',
      properties => {module => {type => 'string', description => 'Module name, such as Mojo::UserAgent'}},
      required   => ['module']
    },
    code => sub ($tool, $args) {
      my $module = $args->{module};
      return $tool->text_result("Not a module name: $module", {is_error => 1}) unless $module =~ /^\w+(?:::\w+)*\z/;
      open my $doc, '-|', 'perldoc', '-o', 'text', '-T', $module
        or return $tool->text_result('Found no perldoc', {is_error => 1});
      my $text = do { local $/; <$doc> };
      return length($text // '') ? $text : $tool->text_result("Found no documentation for $module", {is_error => 1});
    }
  );

  $server->to_stdio;

The name and description are how a model decides to call the tool, so write them for the model rather than for a
human reader. The L<input schema|MCP::Tool/"input_schema"> is enforced before your code runs, so C<$args> is always
valid by the time you see it. Returning a plain string is shorthand for a text result.

Clients may show your server to a human too, and there are a few more attributes to help with that, such as
L<MCP::Implementation/"title">, L<MCP::Implementation/"description">, and L<MCP::Implementation/"icons">.

=head2 Talking to your server

L<MCP::Server/"to_stdio"> speaks JSON-RPC on standard input and output, so you can drive the server by hand. Every
request declares the protocol version it was made with and the capabilities of the client making it.

  $ perl perldoc_stdio.pl
  {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
  {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"perldoc","arguments":{"module":"Mojo::JSON"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}

One JSON object per line, in and out. That is the whole protocol, and it is worth doing once before reaching for a
client.

=head2 Connecting a client

Most MCP hosts launch stdio servers themselves and are configured with a JSON file, C<claude_desktop_config.json>
for Claude Desktop and C<mcp.json> for many others.

  {
    "mcpServers": {
      "perldoc": {
        "command": "perl",
        "args": ["/absolute/path/to/perldoc_stdio.pl"]
      }
    }
  }

Use absolute paths, since the host does not run the command from your working directory, and restart the host to
pick up changes. When a server does not show up, its C<STDERR> is where to look, see L</"Logging">.

=head2 Web applications

The same server becomes an HTTP endpoint with L<MCP::Server/"to_action">, which returns a plain L<Mojolicious>
action.

  use Mojolicious::Lite -signatures;

  use MCP::Server;

  my $server = MCP::Server->new(name => 'PerldocServer');
  $server->tool(...);

  any '/mcp' => $server->to_action;

  app->start;

There is nothing special about that route. It can sit under an C<under>, carry placeholders, or share authentication
with the rest of your application. In a full L<Mojolicious> application it goes into C<startup> like any other.

  sub startup ($self) {
    my $server = MCP::Server->new(name => 'PerldocServer');
    $server->tool(...);
    $self->routes->any('/mcp' => $server->to_action);
  }

Clients reach it with the Streamable HTTP transport, so the same JSON travels in a C<POST> body.

  {
    "mcpServers": {
      "perldoc": {
        "url": "http://127.0.0.1:3000/mcp"
      }
    }
  }

=head2 Testing

L<MCP::Client> can talk directly to your L<MCP::Server> object, which is all you need to test tools, prompts and
resources.

  use Mojo::Base -strict, -signatures;

  use Test::More;
  use MCP::Client;
  use MCP::Server;

  my $server = MCP::Server->new;
  $server->tool(name => 'greet', code => sub ($tool, $args) {"Hello $args->{name}!"});

  my $client = MCP::Client->new(server => $server);
  my $result = $client->call_tool('greet', {name => 'Perl'});
  is $result->{content}[0]{text}, 'Hello Perl!', 'right greeting';

  eval { $client->call_tool('missing') };
  is $@->code, -32602, 'no such tool';

  done_testing;

To include authentication and everything else about HTTP, use it together with L<Test::Mojo>. Sharing the user agent
keeps requests inside the process, so you do not have to start a web server.

  my $t      = Test::Mojo->new('MyApp');
  my $client = MCP::Client->new(ua => $t->ua, url => '/mcp');

And a stdio server can be tested the way a real client would start it.

  my $client = MCP::Client->new(command => ['perl', 'server.pl']);

There are callbacks for everything interactive, such as L<progress reports|MCP::Client/"call_tool"> and
L<questions for the user|MCP::Client/"elicitation">.

=head2 Validating arguments

Input schemas are JSON Schema 2020-12 unless they name another dialect with C<$schema>, and are checked before your
code is reached, so a call with bad arguments never becomes your problem.

  use Mojo::JSON qw(false);

  input_schema => {
    type       => 'object',
    properties => {
      module => {type => 'string', description => 'Module name, such as Mojo::UserAgent'},
      lines  => {type => 'integer', description => 'Maximum number of lines', minimum => 1, maximum => 500}
    },
    required             => ['module'],
    additionalProperties => false
  }

Descriptions are part of the interface, since the model reads them to decide what to pass, and so are the
constraints. A schema that says up front what is acceptable produces fewer failed calls than a tool that says so
afterwards.

=head2 Tool results

Returning a string is shorthand for L<MCP::Tool/"text_result">, hash and array references are encoded as JSON, and there
are constructors for the other content types.

  # Text
  return $tool->text_result('Hello!');

  # Error the model can see and react to
  return $tool->text_result("Found no documentation for $module", {is_error => 1});

  # Image or audio bytes, base64 encoded for you
  return $tool->image_result($png, {mime_type => 'image/png'});
  return $tool->audio_result($wav);

  # Content of a resource, or just a pointer to it
  return $tool->resource_result('file:///perl/config', $text);
  return $tool->resource_link_result('file:///perl/config', {name => 'perl_config'});

Anything the model could react to belongs in the result with the error flag set, such as a name that does not exist
or an argument that makes no sense together with another. If a tool dies, the model only learns that it failed, and the
exception goes to L<MCP::Server/"log"> rather than to the caller, since it can easily contain file system paths or
connection strings. That is a safe fallback and a poor error message, so prefer returning an error result for anything
you can predict.

=head2 Structured results

A tool with an L<output schema|MCP::Tool/"output_schema"> returns data instead of prose, and the client gets a
guarantee about its shape.

  $server->tool(
    name          => 'perl_version',
    description   => 'Version of the Perl interpreter running this server',
    output_schema => {
      type       => 'object',
      properties => {version => {type => 'string'}, release => {type => 'number'}},
      required   => ['version', 'release']
    },
    code => sub ($tool, $args) {
      return {version => "$^V", release => $] + 0};
    }
  );

Structured content is validated against the output schema before it is sent, and data that does not match becomes an
error result, so a tool cannot quietly break its own contract. For structured errors there is
L<MCP::Tool/"structured_result">.

=head2 Prompts

Prompts are templates a user picks deliberately, usually from a menu in the client.

  $server->prompt(
    name        => 'explain',
    description => 'Explain what a Perl module is for',
    arguments   => [{name => 'module', description => 'Module name', required => 1}],
    code        => sub ($prompt, $args) {
      return "Read the documentation of $args->{module} with the perldoc tool, then explain in three sentences "
        . 'what problem it solves and when to reach for it.';
    }
  );

A plain string becomes a user message, and L<MCP::Prompt/"text_prompt"> gives you control over the role.

  return $prompt->text_prompt('You are a Perl mentor.', {role => 'assistant'});

Clients can suggest argument values while the user is typing, if you tell them what to suggest. The same works for the
values of L</"Resource templates">.

  completions => {
    module => sub ($prompt, $value, $args) {
      return [grep {/^\Q$value/i} qw(Mojo::Base Mojo::DOM Mojo::Promise Mojo::UserAgent)];
    }
  }

=head2 Resources

Resources are documents a client can read and attach to a conversation, identified by URI.

  use Config;

  $server->resource(
    uri         => 'file:///perl/config',
    name        => 'perl_config',
    description => 'Configuration of the Perl interpreter running this server',
    mime_type   => 'text/plain',
    code        => sub ($resource) {
      return join "\n", map {"$_=$Config{$_}"} qw(archname osname perlpath version);
    }
  );

Resources take no arguments, only the URI they were registered with. For binary content use
L<MCP::Resource/"binary_resource">, which base64 encodes it for you.

=head2 Resource templates

Documents that are too many to list get a template instead, and your code receives whatever the client filled in.

  $server->resource_template(
    uri_template => 'perl://config/{key}',
    name         => 'perl_config_value',
    description  => 'A single value from the configuration of the Perl interpreter',
    code         => sub ($resource, $args) {
      return undef unless exists $Config{$args->{key}};
      return $Config{$args->{key}} // '';
    }
  );

Optional values, such as those for a search, go into a query.

  uri_template => 'perl://modules{?name,limit}',
  code         => sub ($resource, $args) {
    my $limit = $args->{limit} // 10;
    ...
  }

A template matches every URI of the right shape, so returning C<undef> is how you say that there is nothing there.
Treat the values like any other user input. C<{key}> does not match a slash, but its value may still contain one that
was percent-encoded, which matters as soon as it ends up in a file system path.

=head2 Skills

L<Agent Skills|https://agentskills.io> are directories with instructions for the model, which it only loads when they
are needed. If you have already written some for your project, your server can hand them out together with the tools
they are about.

  my $skills = $server->extension('Skills');
  $skills->skill(path => '/home/sri/skills/code-review');

The directory has to contain a C<SKILL.md> file, and is read once at startup, so restart the server after making
changes. See L<MCP::Skill/"load"> for the details. All files of a skill are also normal resources of the server.

Not every client supports this extension of the protocol yet. It is still in beta, so everything about extensions is
B<EXPERIMENTAL> and might change without warning!

=head2 Apps

A tool can come with a small web page, which the client shows in the conversation, together with the result of the tool.
This is useful for everything that is easier to look at than to describe, such as charts, maps, and forms.

  use Mojo::File qw(path);

  my $apps = $server->extension('Apps');

  $apps->resource(
    uri  => 'ui://release/chart',
    code => sub ($resource) { path('/home/sri/chart.html')->slurp('UTF-8') }
  );

  $apps->tool(
    name => 'release_chart',
    ui   => {resourceUri => 'ui://release/chart'},
    code => sub ($tool, $args) {
      my $result = $tool->text_result('3 releases in May, and 5 in June');
      return {%$result, structuredContent => {may => 3, june => 5}};
    }
  );

The model never sees the page, and neither do clients without support for this extension, so the text has to make sense
on its own. The page itself receives the result from the client with C<postMessage>, and can ask it to call other tools.
The L<official library|https://github.com/modelcontextprotocol/ext-apps> takes care of that, and
L<examples/apps_http.pl|https://github.com/mojolicious/mojo-mcp/blob/main/examples/apps_http.pl> shows how to do it
without one.

Pages run in a sandbox without access to other servers, see L<MCP::Server::Extension::Apps/"resource"> for how to ask
for it.

=head2 Writing extensions

You can also extend the protocol yourself, or bundle tools that belong together for more than one server. An extension
is a subclass of L<MCP::Server::Extension> with a C<register> method.

  package MyApp::Extension::Stats;
  use Mojo::Base 'MCP::Server::Extension', -signatures;

  has 'app';

  sub register ($self) {
    my $server = $self->server;

    # Tell clients about it
    $server->extensions->{'com.example/stats'} = {};

    $server->add_method('com.example/stats' => sub ($server, $params, $context) {
      $context->require_scope('mcp:stats');
      return {uptime => time - $^T, mode => $self->app->mode};
    });
  }

  1;

It is loaded by name, and all other arguments are attributes. For your tests L<MCP::Client/"request"> can call any
method.

  $server->extension('MyApp::Extension::Stats', app => app);

=head2 Non-blocking tools

A tool that returns a L<Mojo::Promise> leaves the server free to handle other requests while it waits, which starts
to matter as soon as it talks to the network.

  use Mojo::URL;
  use Mojo::UserAgent;

  my $ua = Mojo::UserAgent->new;

  $server->tool(
    name         => 'metacpan',
    description  => 'Look up the latest release of a distribution on MetaCPAN',
    input_schema => {type => 'object', properties => {dist => {type => 'string'}}, required => ['dist']},
    code         => sub ($tool, $args) {
      my $url = Mojo::URL->new('https://fastapi.metacpan.org/v1/release');
      push @{$url->path->parts}, $args->{dist};

      return $ua->get_p($url)->then(sub ($tx) {
        my $release = $tx->result->json;
        return "$release->{name} was released on $release->{date} by $release->{author}";
      })->catch(sub ($err) {
        return $tool->text_result("MetaCPAN is unavailable: $err", {is_error => 1});
      });
    }
  );

The promise resolves to whatever a synchronous tool would have returned. Both transports serve other requests while
it is pending, except for stdio on Windows.

Two details are worth copying. The argument becomes a path part instead of being interpolated into the URL, so a
value containing a slash or a question mark cannot change which endpoint is called. And the chain ends in a
C<catch>, which turns a failure into an error result the model can read; a promise that is rejected instead is only
reported as an internal error.

=head2 Progress reports

Long running tools report progress through the L<context|MCP::Server::Context>, the per-request object your code
shares with the transport.

  code => sub ($tool, $args) {
    my $context = $tool->context;

    my $total = @{$args->{modules}};
    my $done  = 0;
    for my $module (@{$args->{modules}}) {
      $context->notify_progress(++$done, $total, "Indexed $module");
      ...
    }

    return "Indexed $total modules";
  }

Notifications travel on the response stream of the request they belong to, which is upgraded from JSON to SSE the
moment there is something to send. That needs no configuration and works behind a pre-forking web server.

Every call gets its own copy of the tool, so the context can also be used after an async boundary. That also means
you cannot store anything in the tool object for the next call.

  code => sub ($tool, $args) {
    my $promise = Mojo::Promise->new;
    Mojo::IOLoop->timer(1 => sub {
      $tool->context->notify_progress(1, 1, 'Finished');
      $promise->resolve('Done');
    });
    return $promise;
  }

Progress is only sent when the client asked for it with a progress token, so C<notify_progress> is always safe to
call.

=head2 Logging

L<MCP::Server::Context/"notify_log"> sends log messages to the client, gated by the level it asked for.

  $context->notify_log(info    => "Looking up $module");
  $context->notify_log(warning => {module => $module, truncated => 1});

Nothing is sent unless the client requested logging for the current request, and messages below the level it asked
for are dropped, so this too is always safe to call.

Your own logs belong on C<STDERR>, which is where L<Mojo::Log> writes and where an MCP host collects them. Never
write to C<STDOUT> from a stdio server, because that is the JSON-RPC channel and a stray C<print> corrupts it.

  # Bad, breaks the stdio transport
  print "Looking up $module\n";

  # Good
  my $log = Mojo::Log->new;
  $log->info("Looking up $module");

=head2 Cancellation

When a client goes away the context emits L<MCP::Server::Context/"cancelled">, so work can stop instead of running
to completion for nobody.

  code => sub ($tool, $args) {
    my $context = $tool->context;
    my $promise = Mojo::Promise->new;
    my $id      = Mojo::IOLoop->recurring(1 => sub {...});
    $context->on(cancelled => sub ($context) { Mojo::IOLoop->remove($id) });
    return $promise;
  }

Code that cannot subscribe to an event polls L<MCP::Server::Context/"is_cancelled"> instead. Both transports feed the
same signal, a closed response stream over HTTP and a C<notifications/cancelled> notification over stdio, so a tool
only has to handle it once. Over stdio that works for tools returning a promise, everything else blocks the server
until it is done.

=head2 Asking the client for input

A tool that needs a decision from the user returns an C<input_required> result instead of a final one, and the client
calls it again with the answer.

  $server->tool(
    name         => 'delete_release',
    input_schema => {type => 'object', properties => {name => {type => 'string'}}, required => ['name']},
    code         => sub ($tool, $args) {
      my $context = $tool->context;
      my $state   = $context->request_state;
      my $confirm = $context->input_response('confirm') // {};
      if ($state && $confirm->{action}) {
        my $ok = $confirm->{action} eq 'accept' && $confirm->{content}{ok};
        return $tool->text_result($ok ? "Deleted $state->{name}" : 'Nothing has been deleted');
      }

      return $tool->input_required({
        confirm => {
          method => 'elicitation/create',
          params => {
            message         => "Really delete $args->{name}?",
            requestedSchema => {type => 'object', properties => {ok => {type => 'boolean'}}}
          }
        }
      }, {name => $args->{name}});
    }
  );

The second argument is state carried across the round trip, and the server remembers nothing. It is sealed with
HMAC-SHA256, bound to the caller, this very tool and its arguments, and given a short lifetime, so a client cannot edit
it on the way back, or ask about one release and then delete another. L<MCP::Server::Context/"request_state"> is
C<undef> for the first call. State that fails any of those checks never reaches your code, the client receives an error
and has to start over.

Clients that did not declare the C<elicitation> capability receive an error instead of the question, so check
L<MCP::Server::Context/"client_capabilities"> first if your tool can do without an answer. And set
L<MCP::Server/"state_secret"> if the server runs in more than one process, see L</"Deployment">.

=head2 Authentication and scopes

An MCP endpoint is authenticated like any other route, and for OAuth 2.0 bearer tokens the HTTP transport has an
L<auth hook|MCP::Server::Transport::HTTP/"auth"> that runs before dispatch.

  any '/mcp' => $server->to_action({
    auth => sub ($c) {
      return undef unless ($c->req->headers->authorization // '') =~ /^Bearer\s+(\S+)$/;
      return undef unless my $token = validate_token($1);
      $c->stash(role => $token->{role});

      # Being allowed to write includes being allowed to read
      my @scopes = @{$token->{scopes}};
      push @scopes, 'mcp:read' if grep { $_ eq 'mcp:write' } @scopes;

      return {principal => $token->{sub}, scopes => \@scopes};
    },
    challenge_scopes => ['mcp:read'],
    metadata_url     => 'https://example.com/.well-known/oauth-protected-resource'
  });

Returning a false value rejects the request with a C<401> and a C<WWW-Authenticate> challenge pointing at the
metadata document. Validating the token is yours to do, since only your application knows the authorization server.
The same is true for scopes that include others. They are compared by name, so the hook has to return all of them.

Primitives can then require scopes, which are checked on every call.

  $server->tool(name => 'delete_release', scopes => ['mcp:write'], code => sub ($tool, $args) {...});

Callers without the scope still see the tool, but calling it is answered with a C<403> and a challenge that names the
missing scopes. That is how a client learns to ask the user for more access, and then calls the tool again. If a tool
should not be visible at all, see L</"Per-caller primitives">.

Scopes are enforced against what the hook granted, so they only protect anything on a server that has one. Without
it no request carries scopes, and a scoped primitive is as reachable as an unscoped one; over stdio, where the
caller is whoever started the process, that is the intended behaviour.

The metadata document tells clients where to get a token.

  get '/.well-known/oauth-protected-resource' => {json => {
    resource              => 'https://example.com/mcp',
    authorization_servers => ['https://auth.example.com'],
    scopes_supported      => ['mcp:read']
  }};

Clients may request everything in C<scopes_supported> right away, so only list the scopes needed to get started, just
like in L<MCP::Server::Transport::HTTP/"challenge_scopes">. The others are requested when a tool needs them.

=head2 Per-caller primitives

The lists of tools, prompts and resources are assembled per request, and L<MCP::Server> emits an event for each one,
so a single server can show different things to different callers.

  $server->on(tools => sub ($server, $tools, $context) {
    my $c = $context->controller;
    return if $c && ($c->stash('role') // '') eq 'admin';
    @$tools = grep { $_->name ne 'delete_release' } @$tools;
  });

The array reference is yours to modify in place, and removing a primitive also makes it uncallable, not merely
invisible. Everything known about the caller is on the L<context|MCP::Server::Context>, including the
L<Mojolicious::Controller> for HTTP requests, which is only there for the HTTP transport. Decide what to hide from
what the context actually says, never from what it fails to say, so an unauthenticated request ends up with the
smallest list rather than the largest.

To keep a primitive visible, but not let everybody use it, change it instead. The objects are copies made for the
current request, so other callers are not affected.

  $server->on(tools => sub ($server, $tools, $context) {
    my $c    = $context->controller;
    my $role = $c ? $c->stash('role') // '' : '';

    for my $tool (@$tools) {

      # More access can be requested from the user, so name the missing scope
      if ($tool->name eq 'export_users' && $role ne 'admin') {
        $tool->scopes(['mcp:export']);
      }

      # A new token would not help, so tell the model about the reason
      elsif ($tool->name eq 'delete_release' && $role ne 'admin') {
        $tool->code(sub ($tool, $args) {
          return $tool->text_result('Only admins can delete releases', {is_error => 1});
        });
      }
    }
  });

Always assign new values like that. The data inside of them, such as a property of a schema, is still shared with the
original. To change something for everybody, use the attributes of the server, such as L<MCP::Server/"tools">.

=head2 Caching

Results that are expensive to produce and rarely change may be cached by clients and gateways, for as long as the
primitive says.

  $server->resource(uri => 'file:///perl/config', cache_ttl => 3_600_000, code => sub ($resource) {...});

Times are in milliseconds, and the default of C<0> means every result has to be revalidated. Lists derive their
hints from the primitives in them, and are marked C<private> as soon as they could differ per caller, which is the
case for every server using the events above, so caching never leaks one caller's view to another. Results of
primitives with scopes are always C<private>.

=head2 Notification streams

Notifications that belong to no request, such as a tool list that changed while a client was connected, need a
stream of their own. Clients open one with C<subscriptions/listen>, which has to be enabled explicitly.

  any '/mcp' => $server->to_action({streaming => 1});

  # Somewhere else in the application
  $server->notify_list_changed('tools');
  $server->notify_resource_updated('file:///perl/config');

Every subscription only receives the notification types it asked for, and updates only for resources the caller is
allowed to read. This is the one part of the protocol that
keeps per-process state, so it is off by default and not compatible with pre-forking web servers. Progress and log
notifications do not depend on it.

=head2 Deployment

An MCP endpoint deploys exactly like the rest of your L<Mojolicious> application, see
L<Mojolicious::Guides::Cookbook/"DEPLOYMENT">. The protocol is stateless, so a pre-forking web server and a load
balancer need no special handling.

  $ ./myapp.pl prefork

Serve a remote endpoint over HTTPS, which the protocol requires and which is usually the reverse proxy's job. Two
settings are worth having as well. L<MCP::Server/"state_secret"> has to be shared by every process that could serve
a retry, or state minted by one worker is rejected by the next, and L<MCP::Server::Transport::HTTP/"origins">
has to list the web pages that may use your server from a browser. By default those are only the ones on localhost,
which protects a server running there from being driven by any other web page.

  my $server = MCP::Server->new(state_secret => $ENV{MCP_STATE_SECRET});

  any '/mcp' => $server->to_action({origins => ['https://example.com']});

Everything except L</"Notification streams"> works under C<prefork>.

=head1 COPYRIGHT AND LICENSE

Copyright (C) 2025-2026, Sebastian Riedel.

This program is free software, you can redistribute it and/or modify it under the terms of the MIT license.

=head1 SEE ALSO

L<MCP::Server>, L<MCP::Client>, L<Mojolicious>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
