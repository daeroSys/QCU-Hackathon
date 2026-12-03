(() => {
  'use strict';
  const DEFAULT_EVENT = 'CCS-SUMMIT';
  const eventId = decodeURIComponent(location.pathname.match(/\/register\/([^/]+)/)?.[1] || new URLSearchParams(location.search).get('event_id') || DEFAULT_EVENT);
  const form = document.querySelector('#registration-form');
  const submit = document.querySelector('#submit-button');
  const banner = document.querySelector('#banner');
  const ticketSection = document.querySelector('#ticket-section');
  let attempt = null;
  let issued = null;
  let eventName = 'CCS Summit';
  const setBanner = (message, visible = true) => { banner.textContent = message; banner.hidden = !visible; };
  const makeId = () => crypto.randomUUID ? crypto.randomUUID() : Array.from(crypto.getRandomValues(new Uint8Array(16)), x => x.toString(16).padStart(2, '0')).join('');
  const safeString = value => typeof value === 'string' ? value : '';

  async function loadEvent() {
    try {
      const response = await fetch(`/api/events/${encodeURIComponent(eventId)}`, {headers:{Accept:'application/json'}});
      const data = await response.json().catch(() => ({}));
      if (!response.ok) {
        document.querySelector('#event-name').textContent = 'Event unavailable';
        document.querySelector('#registration-status').textContent = data.message || 'This event could not be found.';
        form.hidden = true;
        return;
      }
      eventName = safeString(data.name) || eventName;
      document.title = `${eventName} | AIRGATE`;
      document.querySelector('#event-name').innerHTML = eventName === 'CCS Summit' ? 'CCS<br><em>Summit</em>' : '';
      if (eventName !== 'CCS Summit') document.querySelector('#event-name').textContent = eventName;
      document.querySelector('#event-description').textContent = safeString(data.description) || 'Join the College of Computer Studies at Quezon City University.';
      const open = Boolean(data.registration_open);
      document.querySelector('#registration-status').textContent = open ? 'Registration is open' : 'Registration is currently closed';
      if (!open) { form.hidden = true; setBanner('Registration for this event is closed.'); }
    } catch (_) {
      document.querySelector('#registration-status').textContent = 'Organizer server unavailable';
      setBanner('Could not reach the registration server. Check your connection to the organizer’s local network and try again.');
    }
  }
  const formData = () => ({full_name:form.elements.full_name.value.trim().replace(/\s+/g,' '), email:form.elements.email.value.trim().toLowerCase(), organization:form.elements.organization.value.trim(), department:form.elements.department.value.trim()});
  form.addEventListener('input', () => { attempt = null; });
  form.addEventListener('submit', async event => {
    event.preventDefault(); setBanner('', false);
    if (!form.reportValidity()) return;
    const data = formData();
    if (data.full_name.length < 2 || data.full_name.length > 120) return setBanner('Enter a name between 2 and 120 characters.');
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(data.email)) return setBanner('Enter a valid email address.');
    if (!attempt || JSON.stringify(attempt.data) !== JSON.stringify(data)) attempt = {data, requestId:makeId()};
    submit.disabled = true; submit.querySelector('span').textContent = 'Registering…';
    try {
      const response = await fetch(`/api/events/${encodeURIComponent(eventId)}/registrations`, {method:'POST',headers:{'Content-Type':'application/json','Accept':'application/json'},body:JSON.stringify({...data,request_id:attempt.requestId})});
      const body = await response.json().catch(() => ({}));
      if (!response.ok) {
        const messages = {EVENT_NOT_FOUND:'This event could not be found.',REGISTRATION_CLOSED:'Registration for this event is closed.',VALIDATION_ERROR:body.message || 'Check your details and try again.',EMAIL_ALREADY_REGISTERED:'This email is already registered for this event. For privacy, an existing pass cannot be retrieved here.',IDEMPOTENCY_KEY_CONFLICT:'Your registration details changed. Submit again to start a new request.'};
        if (body.error_code === 'IDEMPOTENCY_KEY_CONFLICT') attempt = null;
        setBanner(messages[body.error_code] || body.message || 'Registration failed. Please try again.'); return;
      }
      if (typeof body.ticket_payload !== 'string' || !body.ticket_payload) { setBanner('The server response did not include a valid ticket payload. Please contact event staff.'); return; }
      issued = body;
      document.querySelector('#ticket-name').textContent = safeString(body.participant_name) || data.full_name;
      document.querySelector('#pass-name').textContent = safeString(body.participant_name) || data.full_name;
      document.querySelector('#ticket-ref').textContent = safeString(body.ticket_id) || safeString(body.registration_id) || 'Issued';
      const qr = document.querySelector('#ticket-qr'); qr.replaceChildren();
      if (window.QRCode) new QRCode(qr, {text:body.ticket_payload,width:240,height:240,colorDark:'#000000',colorLight:'#ffffff',correctLevel:QRCode.CorrectLevel.M});
      else { document.querySelector('#qr-warning').hidden = false; document.querySelector('#qr-warning').textContent = 'QR generator file is missing. The signed ticket was issued, but its QR cannot be displayed yet.'; }
      form.closest('.content-grid').hidden = true; ticketSection.hidden = false; ticketSection.scrollIntoView({behavior:'smooth'});
    } catch (_) { setBanner('Could not reach the server. Your form details are still here; retrying will safely reuse this request.'); }
    finally { submit.disabled = false; submit.querySelector('span').textContent = 'Register for CCS Summit'; }
  });
  document.querySelector('#back-button').addEventListener('click', () => {ticketSection.hidden = true; form.closest('.content-grid').hidden = false; document.querySelector('#top').scrollIntoView({behavior:'smooth'});});
  document.querySelector('#download-button').addEventListener('click', () => {
    const canvas = document.querySelector('#ticket-qr canvas');
    if (!canvas || !issued) { document.querySelector('#qr-warning').hidden = false; document.querySelector('#qr-warning').textContent = 'A downloadable ticket requires the local QR generator asset.'; return; }
    const out = document.createElement('canvas'); out.width=1000; out.height=620; const ctx=out.getContext('2d'); ctx.fillStyle='#f2f7f8';ctx.fillRect(0,0,1000,620);ctx.fillStyle='#101d30';ctx.fillRect(0,0,1000,620);ctx.fillStyle='#fff';ctx.fillRect(35,35,930,550);ctx.fillStyle='#087f79';ctx.fillRect(35,35,12,550);ctx.fillStyle='#708292';ctx.font='bold 22px Arial';ctx.fillText('AIRGATE  ·  CCS SUMMIT',80,100);ctx.fillStyle='#172637';ctx.font='bold 42px Arial';ctx.fillText(document.querySelector('#pass-name').textContent,80,180,510);ctx.font='20px Arial';ctx.fillStyle='#667789';ctx.fillText('Quezon City University',80,220);ctx.font='bold 14px Arial';ctx.fillText('TICKET REFERENCE',80,300);ctx.font='bold 24px monospace';ctx.fillStyle='#172637';ctx.fillText(document.querySelector('#ticket-ref').textContent,80,340);ctx.font='16px Arial';ctx.fillStyle='#667789';ctx.fillText('Present this pass to authorized event staff.',80,430);ctx.fillStyle='#fff';ctx.fillRect(650,160,260,260);ctx.drawImage(canvas,660,170,240,240);out.toBlob(blob=>{if(!blob)return;const a=document.createElement('a');a.href=URL.createObjectURL(blob);a.download='airgate-ccs-summit-pass.png';a.click();setTimeout(()=>URL.revokeObjectURL(a.href),1000);});
  });
  loadEvent();
})();
