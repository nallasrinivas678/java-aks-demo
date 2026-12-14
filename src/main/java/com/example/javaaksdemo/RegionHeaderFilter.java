package com.example.javaaksdemo;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;

/**
 * Adds an X-Served-By-Region header to every response, so during a DR drill you can
 * see which region answered a request that went through the global DNS name.
 */
@Component
public class RegionHeaderFilter extends OncePerRequestFilter {

    private final String region;

    public RegionHeaderFilter(@Value("${app.region}") String region) {
        this.region = region;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response,
                                    FilterChain chain) throws ServletException, IOException {
        response.setHeader("X-Served-By-Region", region);
        chain.doFilter(request, response);
    }
}
