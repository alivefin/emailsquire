<?php

namespace App\Http\Controllers\Token;

use App\Http\Controllers\Controller;
use App\Http\Requests\StoreTokenMailboxRequest;
use App\Http\Resources\MailboxResource;
use App\MailServer\Models\Domain;
use App\MailServer\Queries\MailboxList;
use App\MailServer\Repositories\MailboxRepository;
use Illuminate\Http\JsonResponse;
use Illuminate\Support\Str;

class MailboxController extends Controller
{
    /**
     * Creates a mailbox with a random password that is neither shown nor kept. It receives mail at once,
     * but nobody can sign in to it until somebody resets its password in the console, which
     * `password_set: false` says.
     */
    public function store(StoreTokenMailboxRequest $request, Domain $domain, MailboxRepository $mailboxes, MailboxList $list): JsonResponse
    {
        $address = $request->address();
        $mailboxes->create($domain, $address, Str::random(64), $request->integer('quota_bytes'), $request->displayName());

        $row = $list->find($this->domainScope($request), $domain, $address->address()) ?? abort(404);

        return response()->json([...(new MailboxResource($row))->resolve($request), 'password_set' => false], 201);
    }
}
